/* SPDX-License-Identifier: Apache-2.0 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/drivers/display.h>
#include <zephyr/drivers/gpio.h>

LOG_MODULE_REGISTER(main, CONFIG_LOG_DEFAULT_LEVEL);

#define LCD_BL_NODE DT_NODELABEL(lcd_bl)

/*
 * The ST7789V driver supports only RGB565/BGR565/RGB888 pixel formats
 * (display_st7789v.c: get_capabilities), while the cfb character
 * framebuffer is hardwired to 1bpp (PFB ppt = 8). Using cfb against
 * this driver made it read x*y*2 bytes out of a x*y/8 byte buffer --
 * about 108 KB past the allocation -- which is what produced noise on
 * the panel. Draw RGB565 rows directly instead.
 */

/* The panel is 240x240; a whole-frame buffer is 115200 bytes, far more
 * than the C6's usable RAM, so fill and push it in horizontal bands. */
#define PANEL_W 240
#define PANEL_H 240
#define BAND_ROWS 16
#define BAND_PIXELS (PANEL_W * BAND_ROWS)

#define RGB565(r, g, b) \
	((uint16_t)((((r) & 0xF8) << 8) | (((g) & 0xFC) << 3) | ((b) >> 3)))

/* one band buffer, reused for every band */
static uint16_t band[BAND_PIXELS];

static void fill_band(uint16_t color)
{
	for (int i = 0; i < BAND_PIXELS; i++) {
		band[i] = color;
	}
}

/* Push solid bands covering the whole panel in `color`. */
static int fill_screen(const struct device *disp, uint16_t color)
{
	struct display_buffer_descriptor desc = {
		.buf_size = sizeof(band),
		.width = PANEL_W,
		.height = BAND_ROWS,
		.pitch = PANEL_W,
	};

	fill_band(color);

	for (int y = 0; y < PANEL_H; y += BAND_ROWS) {
		int err = display_write(disp, 0, y, &desc, band);

		if (err) {
			return err;
		}
	}
	return 0;
}

static void display_demo(void)
{
	const struct device *const disp = DEVICE_DT_GET(DT_CHOSEN(zephyr_display));
	static const struct gpio_dt_spec bl = GPIO_DT_SPEC_GET(LCD_BL_NODE, gpios);
	struct display_capabilities caps;
	int err;

	if (!device_is_ready(disp)) {
		LOG_ERR("display not ready");
		return;
	}

	display_get_capabilities(disp, &caps);
	LOG_INF("display %s ready (%ux%u fmt 0x%x)", disp->name,
		caps.x_resolution, caps.y_resolution, caps.current_pixel_format);

	if (caps.current_pixel_format != PIXEL_FORMAT_RGB_565) {
		LOG_WRN("expected RGB565, driver is in 0x%x", caps.current_pixel_format);
	}

	/* the panel must come out of reset/standby before it shows anything */
	err = display_blanking_off(disp);
	if (err) {
		LOG_WRN("blanking off: %d", err);
	}

	if (gpio_is_ready_dt(&bl)) {
		err = gpio_pin_configure_dt(&bl, GPIO_OUTPUT_ACTIVE);
		if (err) {
			LOG_WRN("backlight configure: %d", err);
		}
		/* configuring does not drive the pin */
		err = gpio_pin_set_dt(&bl, 1);
		if (err) {
			LOG_WRN("backlight on: %d", err);
		}
	} else {
		LOG_WRN("backlight gpio not ready");
	}

	/* 1: red, to prove the data path with an unmistakable colour */
	err = fill_screen(disp, RGB565(0xFF, 0x00, 0x00));
	LOG_INF("red frame: %d", err);
	k_msleep(2000);

	/* 2: green */
	err = fill_screen(disp, RGB565(0x00, 0xFF, 0x00));
	LOG_INF("green frame: %d", err);
	k_msleep(2000);

	/* 3: blue */
	err = fill_screen(disp, RGB565(0x00, 0x00, 0xFF));
	LOG_INF("blue frame: %d", err);
	k_msleep(2000);

	/* 4: white, then a black marker square so orientation is visible */
	err = fill_screen(disp, RGB565(0xFF, 0xFF, 0xFF));
	LOG_INF("white frame: %d", err);

	LOG_INF("display demo done");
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
