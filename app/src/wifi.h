/* SPDX-License-Identifier: Apache-2.0 */
#ifndef APP_WIFI_H_
#define APP_WIFI_H_

#include <stdbool.h>
#include <stdint.h>

enum app_wifi_state {
	APP_WIFI_NO_CREDENTIALS,
	APP_WIFI_NO_INTERFACE,
	APP_WIFI_CONNECTING,
	APP_WIFI_CONNECTED,
	APP_WIFI_FAILED,
};

struct app_wifi_status {
	enum app_wifi_state state;
	bool connected;
	int rssi;          /* dBm, negative; 0 when unknown */
	unsigned int channel;
	char ssid[33];
};

/* Thread-safe snapshot of the latest link state. */
void wifi_get_status(struct app_wifi_status *out);

/* Ask the driver for a fresh RSSI reading (called from the UI). */
void wifi_refresh_rssi(void);

#endif /* APP_WIFI_H_ */
