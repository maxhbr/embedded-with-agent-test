/* SPDX-License-Identifier: Apache-2.0 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/net/net_ip.h>
#include <zephyr/net/net_if.h>
#include <zephyr/net/socket.h>
#include <zephyr/net/http/client.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>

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
/* /air serves CO2 plus indoor and outdoor temperature in one JSON
 * body, so one request covers the whole display. */
#define CO2_URL    "/air?room=Arbeitszimmer"

/* The JSON body is ~136 bytes; headers need a few hundred more. */
#define CO2_RECV_BUF_LEN 512

/* Fetch immediately once WiFi is up, then every 5 s: faster than the
 * relay's own 20 s cache refresh, but the display should feel live
 * when the window gets opened, and a 5 s HTTP round-trip is still
 * negligible traffic on the LAN. */
#define CO2_POLL_SLEEP K_SECONDS(5)

#define NO_VALUE INT32_MIN

static struct app_co2_status status = {
	.have_value = false,
	.ppm = 0,
	.stale = true,
	.indoor_c = NO_VALUE,
	.indoor_stale = true,
	.outdoor_c = NO_VALUE,
	.outdoor_stale = true,
};

K_MUTEX_DEFINE(co2_status_lock);

void co2_get_status(struct app_co2_status *out)
{
	k_mutex_lock(&co2_status_lock, K_FOREVER);
	*out = status;
	k_mutex_unlock(&co2_status_lock);
}

/* Update the copy shown to the user. On a good fetch the parsed
 * fields are stored; on failure (`ppm < 0`) the previous values are
 * kept and everything is marked stale, so the display keeps its
 * colour and shows STALE rather than pretending it has nothing.
 *
 * Temperature fields are INT32_MIN ("not shown") until first seen and
 * keep their last value on later fetch failures.
 */
static void store_result(const struct app_co2_status *in)
{
	k_mutex_lock(&co2_status_lock, K_FOREVER);
	if (in->ppm >= 0) {
		status.ppm = in->ppm;
		status.have_value = true;
	}
	status.stale = in->stale;
	if (in->indoor_c != NO_VALUE) {
		status.indoor_c = in->indoor_c;
	}
	status.indoor_stale = in->indoor_stale;
	if (in->outdoor_c != NO_VALUE) {
		status.outdoor_c = in->outdoor_c;
	}
	status.outdoor_stale = in->outdoor_stale;
	k_mutex_unlock(&co2_status_lock);
}

/* Pull "ppm" and "stale" out of the JSON body. Deliberately a
 * substring scan rather than a real JSON parser: the relay contract is
 * fixed and this keeps the firmware tiny and inspectable. Returns
 * 0 and fills *ppm on success, -1 if the fields are missing/mangled.
 * The caller guarantees the buffer is NUL-terminated. */
/* Find "key": and return a pointer just past the colon (blanks
 * skipped); NULL when the key is absent. The relay writes JSON with
 * spaces after colons, and this scan must not be confused by keys
 * that end with the searched name ("stale" must not match
 * "indoor_stale"), so the leading quote is part of the needle. */
static const char *json_find(const char *body, const char *key)
{
	const char *p = strstr(body, key);

	if (p == NULL) {
		return NULL;
	}
	p += strlen(key);
	while (*p == ' ' || *p == '\t') {
		p++;
	}
	return p;
}

static int parse_co2_json(const char *body, struct app_co2_status *out)
{
	static const char ppm_key[] = "\"ppm\":";
	static const char stale_key[] = "\"stale\":";
	static const char indoor_key[] = "\"indoor_c\":";
	static const char indoor_stale_key[] = "\"indoor_stale\":";
	static const char outdoor_key[] = "\"outdoor_c\":";
	static const char outdoor_stale_key[] = "\"outdoor_stale\":";
	const char *p;
	char *end;
	long v;
	bool ppm_seen = false, stale_seen = false;

	/* initialise the "parsed" fields; store_result keeps the old
	 * values wherever these stay NO_VALUE */
	out->ppm = NO_VALUE;
	out->indoor_c = NO_VALUE;
	out->outdoor_c = NO_VALUE;
	out->stale = true;
	out->indoor_stale = true;
	out->outdoor_stale = true;

	p = json_find(body, ppm_key);
	if (p != NULL) {
		v = strtol(p, &end, 10);
		if (end != p && v >= 0 && v <= 100000) {
			out->ppm = (int)v;
			ppm_seen = true;
		}
	}

	p = json_find(body, stale_key);
	if (p != NULL) {
		stale_seen = true;
		out->stale = (strncmp(p, "true", 4) == 0);
	}

	p = json_find(body, indoor_key);
	if (p != NULL && *p != 'n') { /* "null" -> no value */
		/* tenths: 22.4 -> 224 (strtol stops at the '.') */
		v = strtol(p, &end, 10) * 10;
		if (end != p && *end == '.' && end[1] >= '0' && end[1] <= '9') {
			v += end[1] - '0';
		}
		out->indoor_c = (int)v;
	}

	p = json_find(body, indoor_stale_key);
	if (p != NULL) {
		out->indoor_stale = (strncmp(p, "true", 4) == 0);
	}

	p = json_find(body, outdoor_key);
	if (p != NULL && *p != 'n') {
		v = strtol(p, &end, 10) * 10;
		if (end != p && *end == '.' && end[1] >= '0' && end[1] <= '9') {
			v += end[1] - '0';
		}
		out->outdoor_c = (int)v;
	}

	p = json_find(body, outdoor_stale_key);
	if (p != NULL) {
		out->outdoor_stale = (strncmp(p, "true", 4) == 0);
	}

	return (ppm_seen && stale_seen) ? 0 : -1;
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
static int fetch_once(struct app_co2_status *out)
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

		if (parse_co2_json((char *)body, out) == 0) {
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
	LOG_INF("co2: polling %s:%u%s every 5s", CO2_SERVER, CO2_PORT,
		CO2_URL);

	for (;;) {
		struct app_co2_status parsed = {
			.ppm = NO_VALUE,
			.stale = true,
			.indoor_c = NO_VALUE,
			.indoor_stale = true,
			.outdoor_c = NO_VALUE,
			.outdoor_stale = true,
		};

		if (fetch_once(&parsed) == 0) {
			parsed.stale = parsed.stale || parsed.indoor_stale ||
				       parsed.outdoor_stale;
			store_result(&parsed);
			if (parsed.ppm != last_ppm) {
				LOG_INF("co2: %d ppm%s", parsed.ppm,
					parsed.stale ? " (stale)" : "");
				last_ppm = parsed.ppm;
			}
		} else {
			/* keep last colour; mark stale so the panel shows
			 * the fetch is not fresh */
			parsed.ppm = NO_VALUE;
			store_result(&parsed);
		}

		k_sleep(CO2_POLL_SLEEP);
	}
}

K_THREAD_DEFINE(co2_tid, 4096, co2_thread, NULL, NULL, NULL, 7, 0, 0);
