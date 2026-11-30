/* SPDX-License-Identifier: Apache-2.0 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/drivers/display.h>
#include <zephyr/drivers/gpio.h>

#ifdef CONFIG_CHARACTER_FRAMEBUFFER
#include <zephyr/display/cfb.h>
#endif

LOG_MODULE_REGISTER(main, CONFIG_LOG_DEFAULT_LEVEL);

#define MAIN_PERIOD K_SECONDS(5)
#define LCD_BL_NODE DT_NODELABEL(lcd_bl)

static void display_demo(void)
{
#ifdef CONFIG_CHARACTER_FRAMEBUFFER
	const struct device *const disp = DEVICE_DT_GET(DT_CHOSEN(zephyr_display));
	static const struct gpio_dt_spec bl = GPIO_DT_SPEC_GET(LCD_BL_NODE, gpios);
	struct display_capabilities caps;
	int err;

	if (!device_is_ready(disp)) {
		LOG_ERR("display not ready");
		return;
	}

	display_get_capabilities(disp, &caps);
	LOG_INF("display %s ready (%ux%u)", disp->name,
		caps.x_resolution, caps.y_resolution);

	err = display_blanking_off(disp);
	if (err) {
		LOG_WRN("blanking off: %d", err);
	}

	if (gpio_is_ready_dt(&bl)) {
		err = gpio_pin_configure_dt(&bl, GPIO_OUTPUT_ACTIVE);
		if (err) {
			LOG_WRN("backlight configure: %d", err);
		}
		/* configuring the pin does not drive it: without this the
		 * panel stays dark even when every frame reaches it */
		err = gpio_pin_set_dt(&bl, 1);
		if (err) {
			LOG_WRN("backlight on: %d", err);
		}
	} else {
		LOG_WRN("backlight gpio not ready");
	}

	err = cfb_framebuffer_init(disp);
	if (err) {
		/* -ENOMEM here means CONFIG_HEAP_MEM_POOL_SIZE is too small:
		 * cfb k_malloc()s x_res*y_res/8 bytes for its 1bpp buffer. */
		LOG_ERR("cfb_framebuffer_init failed (%d)%s", err,
			err == -ENOMEM ? " — raise CONFIG_HEAP_MEM_POOL_SIZE" : "");
		return;
	}

	/* Frame 1: whole panel white. A uniform bright field separates
	 * "no backlight / no pixel data" from "text is too small to see"
	 * when judged from a webcam snapshot. */
	cfb_framebuffer_clear(disp, true);
	err = cfb_framebuffer_finalize(disp);
	LOG_INF("cfb white frame: %d", err);
	k_msleep(2000);

	/* Frame 2: text on black, the normal content. */
	cfb_framebuffer_clear(disp, false);
	cfb_print(disp, "hello from", 40, 60);
	cfb_print(disp, "mysbx sandbox", 20, 90);
	err = cfb_framebuffer_finalize(disp);
	LOG_INF("cfb drawn: %d", err);
#endif
}

int main(void)
{
	LOG_INF("hello from the ESP32-C6 (commit %s)", BUILD_COMMIT);
	LOG_INF("board: %s", CONFIG_BOARD);

	display_demo();

	for (int i = 0;; ++i) {
		k_msleep(5000);
		LOG_INF("alive %d", i);
	}
	return 0;
}
