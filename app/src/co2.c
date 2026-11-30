/* SPDX-License-Identifier: Apache-2.0 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/net/net_ip.h>
#include <zephyr/net/net_if.h>
#include <zephyr/net/socket.h>
#include <zephyr/net/http/client.h>
#include <errno.h>
#include <string.h>

#include "co2.h"

/*
 * CO2 poller: fetch the air quality from the relay on nuc.
 *
 * The relay (myconfig, host nuc, port 8466) speaks plain HTTP and
 * computes level/hint relay-side so this firmware stays dumb: we ask
 * for the JSON variant of /co2, pick "ppm" and "stale" out of the
 * body, and store them. Plain /co2.txt would need only an atoi, but it
 * cannot tell stale data from fresh, which the display must.
 *
 * Target is an IPv4 literal, so no DNS is needed and there is no name
 * that could stop resolving. Blocking connect is bounded by
 * CONFIG_NET_SOCKETS_CONNECT_TIMEOUT; the request itself has its own
 * timeout. All of this runs in a dedicated thread, never on the UI
 * thread.
 */

LOG_MODULE_DECLARE(main, CONFIG_LOG_DEFAULT_LEVEL);

#define CO2_SERVER "192.168.1.92"
#define CO2_PORT   8466
#define CO2_URL    "/co2?room=Arbeitszimmer"

/* The JSON body is ~136 bytes; headers need a few hundred more. */
#define CO2_RECV_BUF_LEN 512

/* Fetch immediately once WiFi is up, then at a slow cadence: the relay
 * refreshes its cache every 20 s, so 30 s is finer-grained than the
 * data and still gentle on the air. */
#define CO2_POLL_SLEEP K_SECONDS(30)

static struct app_co2_status status = {
	.have_value = false,
	.ppm = 0,
	.stale = true,
};

K_MUTEX_DEFINE(co2_status_lock);

void co2_get_status(struct app_co2_status *out)
{
	k_mutex_lock(&co2_status_lock, K_FOREVER);
	*out = status;
	k_mutex_unlock(&co2_status_lock);
}

/* Update the copy shown to the user. Only `ppm`/`have_value` change on
 * a good fetch; `stale` reflects the outcome of the latest attempt.
 *
 * On failure we deliberately keep the last ppm: the display keeps its
 * colour and marks it stale, rather than pretending it has nothing.
 */
static void store_result(int ppm, bool stale)
{
	k_mutex_lock(&co2_status_lock, K_FOREVER);
	if (ppm >= 0) {
		status.ppm = ppm;
		status.have_value = true;
	}
	status.stale = stale;
	k_mutex_unlock(&co2_status_lock);
}

/* Pull "ppm" and "stale" out of the JSON body. Deliberately a
 * substring scan rather than a real JSON parser: the relay contract is
 * fixed and this keeps the firmware tiny and inspectable. Returns
 * 0 and fills *ppm on success, -1 if the fields are missing/mangled.
 * The caller guarantees the buffer is NUL-terminated. */
static int parse_co2_json(const char *body, int *ppm, bool *stale)
{
	static const char ppm_key[] = "\"ppm\":";
	static const char stale_key[] = "\"stale\":";
	char *p;
	long v;
	char *end;

	p = strstr(body, ppm_key);
	if (p == NULL) {
		return -1;
	}
	v = strtol(p + sizeof(ppm_key) - 1, &end, 10);
	if (end == p + sizeof(ppm_key) - 1 || v < 0 || v > 100000) {
		return -1;
	}
	*ppm = (int)v;

	p = strstr(body, stale_key);
	if (p == NULL) {
		return -1;
	}
	/* the relay writes JSON with a space after the colon
	 * ("\"stale\": true"), so skip blanks before the value */
	p += sizeof(stale_key) - 1;
	while (*p == ' ' || *p == '\t') {
		p++;
	}
	*stale = (strncmp(p, "true", 4) == 0);

	return 0;
}

/* No-op response callback: required by http_client_req() (it rejects
 * a NULL callback with -EINVAL). The parsed response is read from
 * req.internal.response after the call returns. */
static int response_cb(struct http_response *rsp,
		       enum http_final_call final_data,
		       void *user_data)
{
	ARG_UNUSED(rsp);
	ARG_UNUSED(final_data);
	ARG_UNUSED(user_data);
	return 0;
}

/* One HTTP GET against the relay. Returns 0 on success with the
 * parsed values in `ppm` and `relay_stale`; -1 on socket/HTTP/parse
 * trouble. */
static int fetch_once(int *ppm, bool *relay_stale)
{
	static uint8_t recv_buf[CO2_RECV_BUF_LEN];
	struct sockaddr_in addr = { 0 };
	int sock = -1;
	int ret = -1;

	addr.sin_family = AF_INET;
	addr.sin_port = htons(CO2_PORT);
	if (zsock_inet_pton(AF_INET, CO2_SERVER, &addr.sin_addr) != 1) {
		LOG_ERR("relay address not parseable");
		return -1;
	}

	sock = zsock_socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (sock < 0) {
		LOG_WRN("socket: %d", -errno);
		return -1;
	}

	if (zsock_connect(sock, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		LOG_WRN("connect %s:%u: %d", CO2_SERVER, CO2_PORT, -errno);
		goto out;
	}

	static struct http_request req = {
		.method = HTTP_GET,
		.url = CO2_URL,
		.host = CO2_SERVER,
		.protocol = "HTTP/1.1",
		/* The response callback is MANDATORY: http_client_req()
		 * returns -EINVAL when req->response is NULL, even though
		 * the parsed response also lands in internal.response. We
		 * only need the parsed result, so it does nothing. */
		.response = response_cb,
		.recv_buf = recv_buf,
		.recv_buf_len = sizeof(recv_buf),
	};
	int sent = http_client_req(sock, &req, 10 * MSEC_PER_SEC, NULL);

	if (sent < 0) {
		LOG_WRN("http_client_req: %d", sent);
		goto out;
	}

	if (req.internal.response.http_status_code != 200) {
		LOG_WRN("relay status %u", req.internal.response.http_status_code);
		goto out;
	}

	/* body_frag_start may be NULL if there was no body at all */
	if (req.internal.response.body_frag_start == NULL) {
		LOG_WRN("no body in relay response");
		goto out;
	}

	/* The body lives in recv_buf at body_frag_start / body_frag_len.
	 * NUL-terminate it in place so parse_co2_json's strstr cannot run
	 * past the received data.
	 *
	 * NOTE: req.data_len is NOT the total received length here —
	 * http_client_req() overwrites it with the unprocessed leftover,
	 * which is 0 for a response that fits in one buffer. Terminate at
	 * body_frag_len instead; using data_len would clobber the first
	 * byte of the response and fail every parse. */
	{
		uint8_t *body = req.internal.response.body_frag_start;
		size_t body_len = req.internal.response.body_frag_len;
		size_t room_left = sizeof(recv_buf) - (size_t)(body - recv_buf);

		if (body_len + 1 > room_left) {
			LOG_WRN("body truncated (%zu B)", body_len);
			goto out;
		}
		body[body_len] = '\0';

		if (parse_co2_json((char *)body, ppm, relay_stale) == 0) {
			ret = 0;
		} else {
			LOG_WRN("unparseable body: %s", (char *)body);
		}
	}

out:
	zsock_close(sock);
	return ret;
}

/* Wait for an IP address: the wifi thread joins asynchronously, and
 * DHCP assigns 192.168.1.x a few seconds after boot. Poll the
 * connection status rather than wiring a net_mgmt event, keeping this
 * module independent of wifi.c. */
static void wait_for_network(void)
{
	for (;;) {
		struct net_if *iface = net_if_get_default();

		if (iface != NULL &&
		    net_if_ipv4_get_global_addr(iface, NET_ADDR_PREFERRED) != NULL) {
			return;
		}
		k_msleep(1000);
	}
}

static void co2_thread(void *a, void *b, void *c)
{
	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);

	int last_ppm = -1;

	wait_for_network();
	LOG_INF("co2: polling %s:%u%s every 30s", CO2_SERVER, CO2_PORT,
		CO2_URL);

	for (;;) {
		int ppm = -1;
		bool relay_stale = false;

		if (fetch_once(&ppm, &relay_stale) == 0) {
			store_result(ppm, relay_stale);
			if (ppm != last_ppm) {
				LOG_INF("co2: %d ppm%s", ppm,
					relay_stale ? " (stale)" : "");
				last_ppm = ppm;
			}
		} else {
			/* keep last colour; mark stale so the panel shows
			 * the fetch is not fresh */
			store_result(-1, true);
		}

		k_sleep(CO2_POLL_SLEEP);
	}
}

K_THREAD_DEFINE(co2_tid, 4096, co2_thread, NULL, NULL, NULL, 7, 0, 0);
