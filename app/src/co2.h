/* SPDX-License-Identifier: Apache-2.0 */
#ifndef APP_CO2_H_
#define APP_CO2_H_

#include <stdbool.h>
#include <stdint.h>

/* Snapshot of the air-quality reading shown on the panel.
 *
 * The values come from the read-only relay on nuc (plain HTTP JSON,
 * contract recorded in myconfig's TODO_implement_grafana_relay.md).
 * This module stores only the numbers and staleness flags; the
 * colour thresholds and hint texts live in main.c with the rest of
 * the presentation.
 *
 * The combined /air endpoint serves everything in one request:
 * ppm and indoor_c for the chosen room, outdoor_c for the weather
 * location (Augsburg). Missing fields stay INT32_MIN ("not shown"). */
struct app_co2_status {
	bool have_value; /* at least one good fetch ever succeeded */
	int ppm;         /* last good CO2 value from the relay */
	bool stale;      /* last fetch failed, or the relay flagged its
			  * cached value stale */
	int indoor_c;   /* AirCO2NTROL probe temperature, tenths of a
			  * degree (224 == 22.4 C); INT32_MIN = none */
	bool indoor_stale;
	int outdoor_c;   /* outdoor (Augsburg) temperature, tenths of a
			  * degree; INT32_MIN = none */
	bool outdoor_stale;
};

/* Thread-safe snapshot of the latest reading. */
void co2_get_status(struct app_co2_status *out);

#endif /* APP_CO2_H_ */
