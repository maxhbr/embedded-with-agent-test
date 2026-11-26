/* SPDX-License-Identifier: Apache-2.0 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/reboot.h>

LOG_MODULE_REGISTER(main, CONFIG_LOG_DEFAULT_LEVEL);

#define MAIN_PERIOD K_SECONDS(5)

int main(void)
{
	LOG_INF("hello from the ESP32-C6 (commit %s)", BUILD_COMMIT);
	LOG_INF("board: %s", CONFIG_BOARD);

	for (int i = 0;; ++i) {
		k_msleep(5000);
		LOG_INF("alive %d", i);
	}
	return 0;
}
