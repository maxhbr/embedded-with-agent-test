/* SPDX-License-Identifier: Apache-2.0 */
#ifndef APP_CO2_H_
#define APP_CO2_H_

#include <stdbool.h>
#include <stdint.h>

/* Snapshot of the CO2 reading shown on the panel.
 *
 * The value comes from the read-only relay on nuc (plain HTTP JSON,
 * contract recorded in myconfig's TODO_implement_grafana_relay.md).
 * This module stores only ppm and the relay's staleness flag; the
 * colour thresholds and hint texts live in main.c with the rest of
 * the presentation. */
struct app_co2_status {
	bool have_value; /* at least one good fetch ever succeeded */
	int ppm;         /* last good value from the relay */
	bool stale;      /* last fetch failed, or the relay flagged its
			  * cached value stale */
};

/* Thread-safe snapshot of the latest reading. */
void co2_get_status(struct app_co2_status *out);

#endif /* APP_CO2_H_ */
