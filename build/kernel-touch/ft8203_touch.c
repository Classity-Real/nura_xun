// SPDX-License-Identifier: GPL-2.0-only
/*
 * Touch driver for the FocalTech FT8203 capacitive controller, as wired to
 * the SPI bus on the Xiaomi Redmi Pad SE (xun / SM6225).
 *
 * This part ships with no application firmware resident: it answers a
 * handful of ROM-loader commands at power-up and nothing else until a
 * firmware image has been pushed to it over SPI and it has jumped to it.
 * Everything below exists to get through that handshake, then to turn the
 * touch frames the running firmware emits into normal evdev multitouch
 * events, calibrated for this specific panel.
 *
 * Independently written against the FT8203 register-level behavior
 * observed on this unit (ROM-loader handshake, CRC'd SPI frames, firmware
 * block upload with an ECC trailer, and the touch/gesture frame layout);
 * it does not borrow code or structure from any other xun bring-up tree.
 */

#include <drm/drm_panel.h>
#include <linux/bitops.h>
#include <linux/delay.h>
#include <linux/firmware.h>
#include <linux/gpio/consumer.h>
#include <linux/input.h>
#include <linux/input/mt.h>
#include <linux/input/touchscreen.h>
#include <linux/kstrtox.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/spi/spi.h>
#include <linux/sysfs.h>
#include <linux/unaligned.h>

/* ------------------------------------------------------------------ */
/* Wire-level constants                                               */
/* ------------------------------------------------------------------ */

/* SPI command bytes the ROM loader and the running firmware both answer */
enum ft8203_cmd {
	FT_CMD_LOADER_START	= 0x55, /* wake the ROM loader, no payload */
	FT_CMD_LOADER_ID	= 0x90, /* 2-byte ROM id readback */
	FT_CMD_SET_ADDRESS	= 0xad, /* 3-byte block address */
	FT_CMD_WRITE_BLOCK	= 0xae, /* firmware payload, <= FT_BLOCK_MAX */
	FT_CMD_PROGRAM		= 0xcc, /* commit staged blocks, 6-byte length */
	FT_CMD_PROGRAM_DONE	= 0xce, /* poll byte, 0xa5 once flashed */
	FT_CMD_PROGRAM_ECC	= 0xcd, /* 2-byte ECC the device computed */
	FT_CMD_RUN_APP		= 0x08, /* jump to the uploaded firmware */
	FT_CMD_CHIP_ID_HI	= 0xa3,
	FT_CMD_CHIP_ID_LO	= 0x9f,
	FT_CMD_TOUCH_FRAME	= 0x01, /* live touch/point report */
	FT_CMD_GESTURE_ARM	= 0xd0, /* 1 = watch for gestures while asleep */
	FT_CMD_GESTURE_READ	= 0xd3, /* which gesture fired */
};

/* Gesture sub-registers the vendor firmware wants enabled individually */
static const u8 ft8203_gesture_enable_regs[] = { 0xd1, 0xd2, 0xd5, 0xd6, 0xd7, 0xd8 };

#define FT_GESTURE_PAYLOAD_LEN	28
#define FT_GESTURE_DOUBLE_TAP	0x24

#define FT_BLOCK_MAX		4096U
#define FT_TOUCH_FRAME_LEN	90
#define FT_MAX_CONTACTS		10

#define FT_FW_NAME_HUAXING	"focaltech_ts_fw_huaxing_ft8203.bin"
#define FT_FW_NAME_BOE		"focaltech_ts_fw_boe_ft8203.bin"

/*
 * Native digitizer span sampled off this unit, versus the 1200x1920 panel
 * it sits on. Kept as instance fields (not #defines) because they were
 * only knowable empirically, by sysfs probing a bare board, and a future
 * panel revision may need different numbers without a driver rebuild.
 */
#define FT_DIGITIZER_W_DEFAULT	1536
#define FT_DIGITIZER_H_DEFAULT	2400

#define FT_PANEL_W		1200
#define FT_PANEL_H		1920

struct ft8203_touch {
	struct spi_device	*spi;
	struct mutex		bus_lock;
	u8			*txbuf;
	u8			*rxbuf;

	struct gpio_desc	*reset_gpio;

	struct input_dev	*touch_dev;
	struct input_dev	*wake_dev;
	struct touchscreen_properties axes;

	/* live calibration, seeded from the axes above at probe time */
	bool	flip_x;
	bool	flip_y;
	u16	digitizer_w;
	u16	digitizer_h;
	u16	last_point_x;
	u16	last_point_y;

	bool	gesture_armed;
	bool	gesture_pending_drain;

	struct drm_panel_follower	panel_follower;
	struct delayed_work		follower_bind_work;
	int				follower_bind_attempts;
};

/* ------------------------------------------------------------------ */
/* SPI transaction layer                                               */
/* ------------------------------------------------------------------ */

/*
 * Every exchange with the controller is a single full-duplex SPI transfer
 * built the same way: command byte, a fixed 0xa0 marker on a read, a
 * 16-bit big-endian length, then either the write payload or three don't-
 * care bytes the device fills with status + the read payload + a
 * CRC-16/X-25 over that payload.
 */
static u16 ft8203_crc16_x25(const u8 *data, size_t len)
{
	u16 crc = 0xffff;

	while (len--) {
		crc ^= *data++;
		for (unsigned int bit = 0; bit < 8; bit++)
			crc = (crc & 1) ? (crc >> 1) ^ 0x8408 : crc >> 1;
	}
	return crc;
}

static int ft8203_transact(struct ft8203_touch *ft, size_t frame_len,
			    bool is_read, size_t payload_len)
{
	struct spi_transfer xfer = {
		.tx_buf = ft->txbuf,
		.rx_buf = ft->rxbuf,
		.len = frame_len,
	};
	int rc;

	for (unsigned int tries = 0; tries < 3; tries++) {
		memset(ft->rxbuf, 0, frame_len);
		rc = spi_sync_transfer(ft->spi, &xfer, 1);
		/* the part needs a short gap before it will answer again */
		usleep_range(150, 250);
		if (rc)
			continue;

		if (ft->rxbuf[3] & 0xa0) {
			rc = -EIO;
			continue;
		}

		if (is_read) {
			u16 got = ft->rxbuf[7 + payload_len] |
				  (ft->rxbuf[8 + payload_len] << 8);

			if (ft8203_crc16_x25(ft->rxbuf + 7, payload_len) != got) {
				rc = -EBADMSG;
				continue;
			}
		}
		return 0;
	}
	return rc;
}

static int ft8203_reg_read(struct ft8203_touch *ft, u8 reg, u8 *out, size_t len)
{
	int rc;

	memset(ft->txbuf, 0, len + 9);
	ft->txbuf[0] = reg;
	ft->txbuf[1] = 0xa0;
	put_unaligned_be16(len, &ft->txbuf[2]);

	rc = ft8203_transact(ft, len + 9, true, len);
	if (!rc)
		memcpy(out, ft->rxbuf + 7, len);
	return rc;
}

static int ft8203_reg_write(struct ft8203_touch *ft, u8 reg, const u8 *data, size_t len)
{
	size_t frame_len = len ? len + 7 : 4;

	if (len > FT_BLOCK_MAX)
		return -EINVAL;

	memset(ft->txbuf, 0, frame_len);
	ft->txbuf[0] = reg;
	put_unaligned_be16(len, &ft->txbuf[2]);
	if (len)
		memcpy(ft->txbuf + 7, data, len);

	return ft8203_transact(ft, frame_len, false, len);
}

static void ft8203_pulse_reset(struct ft8203_touch *ft)
{
	if (!ft->reset_gpio)
		return;
	gpiod_set_value_cansleep(ft->reset_gpio, 1);
	msleep(20);
	gpiod_set_value_cansleep(ft->reset_gpio, 0);
}

/* ------------------------------------------------------------------ */
/* Firmware upload                                                     */
/* ------------------------------------------------------------------ */

/*
 * The image carries its own word-count/complement pair at offset 0x100 and
 * is checked in at the end with a 16-bit ECC the ROM loader recomputes
 * independently, so a torn or mismatched blob is caught before FT_CMD_RUN_APP
 * is ever issued.
 */
static u16 ft8203_image_ecc(const u8 *data, size_t len)
{
	u16 ecc = 0;

	for (size_t i = 0; i + 1 < len; i += 2) {
		ecc ^= get_unaligned_be16(&data[i]);
		for (unsigned int bit = 0; bit < 16; bit++)
			ecc = (ecc & 1) ? (ecc >> 1) ^ 0x8408 : ecc >> 1;
	}
	return ecc;
}

static int ft8203_enter_loader(struct ft8203_touch *ft)
{
	u8 rom_id[2];
	int rc = -ENODEV;

	for (unsigned int tries = 0; tries < 6; tries++) {
		ft8203_pulse_reset(ft);
		msleep(150);

		rc = ft8203_reg_write(ft, FT_CMD_LOADER_START, NULL, 0);
		if (rc) {
			msleep(50);
			continue;
		}
		msleep(20);

		rc = ft8203_reg_read(ft, FT_CMD_LOADER_ID, rom_id, sizeof(rom_id));
		dev_dbg(&ft->spi->dev, "loader probe #%u: rc=%d id=%02x%02x\n",
			tries, rc, rom_id[0], rom_id[1]);

		/* the low ID byte varies by stepping; the family byte doesn't */
		if (!rc && rom_id[0] == 0x82)
			return 0;
		rc = -ENODEV;
	}
	return rc;
}

static int ft8203_push_image(struct ft8203_touch *ft, const u8 *img, size_t img_len)
{
	unsigned int word_count, offset;
	size_t fw_len;
	u8 poll, ecc_bytes[2], commit[6];
	int rc;

	if (img_len < 0x104)
		return -EINVAL;

	word_count = get_unaligned_be16(&img[0x100]);
	if ((u16)(word_count + get_unaligned_be16(&img[0x102])) != 0xffff)
		return -EINVAL; /* header self-check failed */

	fw_len = (size_t)word_count * 2;
	if (fw_len < 0x104 || fw_len > 96 * 1024 || fw_len > img_len)
		return -EINVAL;

	rc = ft8203_enter_loader(ft);
	if (rc)
		return rc;

	for (offset = 0; offset < fw_len; offset += FT_BLOCK_MAX) {
		size_t n = min_t(size_t, fw_len - offset, FT_BLOCK_MAX);
		u8 addr[3] = { offset >> 16, offset >> 8, offset };

		rc = ft8203_reg_write(ft, FT_CMD_SET_ADDRESS, addr, sizeof(addr));
		if (rc)
			return rc;
		rc = ft8203_reg_write(ft, FT_CMD_WRITE_BLOCK, img + offset, n);
		if (rc)
			return rc;
	}

	memset(commit, 0, sizeof(commit));
	commit[3] = fw_len >> 16;
	commit[4] = fw_len >> 8;
	commit[5] = fw_len;
	rc = ft8203_reg_write(ft, FT_CMD_PROGRAM, commit, sizeof(commit));
	if (rc)
		return rc;

	msleep(20);
	for (unsigned int tries = 0; tries < 100; tries++) {
		rc = ft8203_reg_read(ft, FT_CMD_PROGRAM_DONE, &poll, 1);
		if (rc)
			return rc;
		if (poll == 0xa5)
			break;
		usleep_range(1000, 2000);
	}
	if (poll != 0xa5)
		return -ETIMEDOUT;

	rc = ft8203_reg_read(ft, FT_CMD_PROGRAM_ECC, ecc_bytes, sizeof(ecc_bytes));
	if (rc)
		return rc;
	if (ft8203_image_ecc(img, fw_len) != get_unaligned_be16(ecc_bytes))
		return -EBADMSG; /* the device's checksum disagrees with ours */

	rc = ft8203_reg_write(ft, FT_CMD_RUN_APP, NULL, 0);
	if (rc)
		return rc;
	msleep(210); /* application boot time before it will answer again */
	return 0;
}

static int ft8203_boot_firmware(struct ft8203_touch *ft)
{
	const struct firmware *fw;
	const char *dt_name = NULL;
	int rc;

	if (device_property_read_string(&ft->spi->dev, "firmware-name", &dt_name))
		dt_name = NULL;

	rc = request_firmware(&fw, dt_name ?: FT_FW_NAME_HUAXING, &ft->spi->dev);
	if (rc && (!dt_name || strcmp(dt_name, FT_FW_NAME_BOE)))
		rc = request_firmware(&fw, FT_FW_NAME_BOE, &ft->spi->dev);
	if (rc)
		return dev_err_probe(&ft->spi->dev, rc, "no touch firmware found\n");

	/* the loader only answers reliably at a low SCLK */
	ft->spi->max_speed_hz = 1000000;
	spi_setup(ft->spi);

	rc = -EIO;
	for (unsigned int tries = 0; tries < 3 && rc; tries++) {
		mutex_lock(&ft->bus_lock);
		rc = ft8203_push_image(ft, fw->data, fw->size);
		mutex_unlock(&ft->bus_lock);
		if (rc) {
			dev_info(&ft->spi->dev, "firmware push attempt %u failed: %d\n",
				  tries, rc);
			msleep(100);
		}
	}
	release_firmware(fw);

	ft->spi->max_speed_hz = 10000000;
	spi_setup(ft->spi);

	if (rc)
		dev_err(&ft->spi->dev, "giving up on firmware upload: %d\n", rc);
	return rc;
}

/* ------------------------------------------------------------------ */
/* Touch-point calibration                                            */
/* ------------------------------------------------------------------ */

/*
 * Maps one digitizer sample onto panel pixel space. The digitizer's own
 * span and the two axis flips are runtime-adjustable (see the sysfs group
 * below): the controller is wired through the same SPI node on three known
 * panel/touch variants of this tablet, and nothing short of probing a live
 * unit says which one a given board has, so the values seeded from DT are
 * a starting point, not a certainty.
 */
static bool ft8203_map_point(struct ft8203_touch *ft, u16 raw_x, u16 raw_y,
			      u16 *panel_x, u16 *panel_y)
{
	u32 x, y;

	ft->last_point_x = raw_x;
	ft->last_point_y = raw_y;

	if (raw_x >= ft->digitizer_w || raw_y >= ft->digitizer_h)
		return false;

	x = min_t(u32, (u32)raw_x * FT_PANEL_W / ft->digitizer_w, FT_PANEL_W - 1);
	y = min_t(u32, (u32)raw_y * FT_PANEL_H / ft->digitizer_h, FT_PANEL_H - 1);

	if (ft->flip_x)
		x = (FT_PANEL_W - 1) - x;
	if (ft->flip_y)
		y = (FT_PANEL_H - 1) - y;

	*panel_x = x;
	*panel_y = y;
	return true;
}

/* ------------------------------------------------------------------ */
/* Gesture (double-tap wake) handling                                  */
/* ------------------------------------------------------------------ */

static int ft8203_arm_gesture_mode(struct ft8203_touch *ft)
{
	u8 one = 1, readback = 0;
	int rc;

	mutex_lock(&ft->bus_lock);
	for (size_t i = 0; i < ARRAY_SIZE(ft8203_gesture_enable_regs); i++)
		ft8203_reg_write(ft, ft8203_gesture_enable_regs[i], &one, 1);
	rc = ft8203_reg_write(ft, FT_CMD_GESTURE_ARM, &one, 1);
	if (!rc)
		rc = ft8203_reg_read(ft, FT_CMD_GESTURE_ARM, &readback, 1);
	mutex_unlock(&ft->bus_lock);

	if (rc || readback != 1) {
		dev_info(&ft->spi->dev, "gesture mode refused (rc=%d state=%u)\n",
			 rc, readback);
		return rc ?: -EOPNOTSUPP;
	}

	if (device_may_wakeup(&ft->spi->dev))
		enable_irq_wake(ft->spi->irq);
	ft->gesture_armed = true;
	return 0;
}

static int ft8203_disarm_gesture_mode(struct ft8203_touch *ft)
{
	u8 zero = 0;
	int rc = 0;

	if (!ft->gesture_armed)
		return 0;

	mutex_lock(&ft->bus_lock);
	rc = ft8203_reg_write(ft, FT_CMD_GESTURE_ARM, &zero, 1);
	mutex_unlock(&ft->bus_lock);

	if (device_may_wakeup(&ft->spi->dev))
		disable_irq_wake(ft->spi->irq);
	ft->gesture_armed = false;
	return rc;
}

static void ft8203_report_wake_tap(struct ft8203_touch *ft)
{
	struct input_dev *dev = ft->touch_dev;

	if (ft->wake_dev) {
		input_report_key(ft->wake_dev, KEY_WAKEUP, 1);
		input_sync(ft->wake_dev);
		input_report_key(ft->wake_dev, KEY_WAKEUP, 0);
		input_sync(ft->wake_dev);
	}

	/* libinput drops key events from a touch device, so also fake a tap
	 * near the middle of the panel to nudge anything watching for one */
	input_report_key(dev, KEY_WAKEUP, 1);
	input_report_key(dev, KEY_WAKEUP, 0);
	input_mt_slot(dev, 0);
	input_mt_report_slot_state(dev, MT_TOOL_FINGER, true);
	input_report_abs(dev, ABS_MT_POSITION_X, FT_PANEL_W / 2);
	input_report_abs(dev, ABS_MT_POSITION_Y, FT_PANEL_H / 2);
	input_report_key(dev, BTN_TOUCH, 1);
	input_mt_sync_frame(dev);
	input_sync(dev);

	usleep_range(20000, 30000);

	input_mt_slot(dev, 0);
	input_mt_report_slot_state(dev, MT_TOOL_FINGER, false);
	input_report_key(dev, BTN_TOUCH, 0);
	input_mt_sync_frame(dev);
	input_sync(dev);
}

/* Consumes whatever gesture is sitting in the controller's buffer; returns
 * true if it was a recognized double-tap. */
static bool ft8203_drain_gesture(struct ft8203_touch *ft)
{
	u8 payload[FT_GESTURE_PAYLOAD_LEN];
	int rc;

	mutex_lock(&ft->bus_lock);
	rc = ft8203_reg_read(ft, FT_CMD_GESTURE_READ, payload, sizeof(payload));
	mutex_unlock(&ft->bus_lock);

	if (rc || payload[0] != FT_GESTURE_DOUBLE_TAP)
		return false;

	ft8203_report_wake_tap(ft);
	return true;
}

/*
 * A gesture IRQ arrives while SPI may still be unreachable (the controller
 * woke before the rest of the SoC did), so the handler just masks the line
 * and leaves the event queued; this drains it once it's safe to talk to the
 * bus again, either from ->resume() or from the panel coming back on after
 * an aborted suspend that never reached ->resume() at all.
 */
static void ft8203_drain_pending_wake(struct ft8203_touch *ft)
{
	if (!ft->gesture_pending_drain)
		return;

	ft8203_drain_gesture(ft);
	ft->gesture_pending_drain = false;
	enable_irq(ft->spi->irq);
}

/* ------------------------------------------------------------------ */
/* drm_panel_follower glue                                            */
/* ------------------------------------------------------------------ */

static int ft8203_panel_on(struct drm_panel_follower *follower)
{
	struct ft8203_touch *ft = container_of(follower, struct ft8203_touch,
						panel_follower);

	ft8203_drain_pending_wake(ft);
	return ft8203_disarm_gesture_mode(ft);
}

static int ft8203_panel_going_off(struct drm_panel_follower *follower)
{
	struct ft8203_touch *ft = container_of(follower, struct ft8203_touch,
						panel_follower);

	return ft8203_arm_gesture_mode(ft);
}

static const struct drm_panel_follower_funcs ft8203_follower_ops = {
	.panel_enabled = ft8203_panel_on,
	.panel_disabling = ft8203_panel_going_off,
};

/* The panel driver may not have registered yet when this probes; keep
 * retrying the follower link for a while rather than failing outright. */
static void ft8203_try_bind_follower(struct work_struct *work)
{
	struct ft8203_touch *ft = container_of(work, struct ft8203_touch,
						follower_bind_work.work);
	int rc = devm_drm_panel_add_follower(&ft->spi->dev, &ft->panel_follower);

	if (rc == -EPROBE_DEFER && ++ft->follower_bind_attempts < 30) {
		schedule_delayed_work(&ft->follower_bind_work, msecs_to_jiffies(1000));
		return;
	}
	if (rc && rc != -ENODEV)
		dev_info(&ft->spi->dev, "no panel to follow: %d\n", rc);
}

static void ft8203_cancel_bind_work(void *data)
{
	cancel_delayed_work_sync(data);
}

/* ------------------------------------------------------------------ */
/* Touch-frame IRQ                                                    */
/* ------------------------------------------------------------------ */

static void ft8203_emit_frame(struct ft8203_touch *ft, const u8 *frame)
{
	struct input_dev *dev = ft->touch_dev;
	unsigned int n_contacts = frame[1] & 0x0f;
	bool any_down = false;

	if (n_contacts > FT_MAX_CONTACTS)
		return;

	for (unsigned int i = 0; i < n_contacts; i++) {
		const u8 *rec = &frame[2 + i * 6];
		unsigned int status = rec[0] >> 6;
		unsigned int slot = rec[2] >> 4;
		u16 px, py;

		if (slot >= FT_MAX_CONTACTS)
			break;

		input_mt_slot(dev, slot);

		if (status == 1 || (rec[0] & 0x10)) {
			input_mt_report_slot_state(dev, MT_TOOL_FINGER, false);
			continue;
		}
		if (status != 0 && status != 2)
			continue;

		if (!ft8203_map_point(ft, ((rec[0] & 0x0f) << 8) | rec[1],
				       ((rec[2] & 0x0f) << 8) | rec[3],
				       &px, &py))
			continue;

		any_down = true;
		input_mt_report_slot_state(dev, MT_TOOL_FINGER, true);
		input_report_abs(dev, ABS_MT_POSITION_X, px);
		input_report_abs(dev, ABS_MT_POSITION_Y, py);
	}

	input_report_key(dev, BTN_TOUCH, any_down);
	input_mt_sync_frame(dev);
	input_sync(dev);
}

static bool ft8203_frame_is_idle(const u8 *frame)
{
	return frame[1] == 0xff && frame[2] == 0xff && frame[3] == 0xff &&
	       frame[4] == 0xff && frame[5] == 0xff;
}

static irqreturn_t ft8203_irq_thread(int irq, void *data)
{
	struct ft8203_touch *ft = data;
	u8 frame[FT_TOUCH_FRAME_LEN];
	int rc;

	if (ft->gesture_armed) {
		disable_irq_nosync(irq);
		ft->gesture_pending_drain = true;
		return IRQ_HANDLED;
	}

	mutex_lock(&ft->bus_lock);
	rc = ft8203_reg_read(ft, FT_CMD_TOUCH_FRAME, frame, sizeof(frame));
	mutex_unlock(&ft->bus_lock);

	if (rc) {
		dev_dbg_ratelimited(&ft->spi->dev, "frame read failed: %d\n", rc);
		return IRQ_HANDLED;
	}

	if (ft8203_frame_is_idle(frame)) {
		input_mt_sync_frame(ft->touch_dev);
		input_report_key(ft->touch_dev, BTN_TOUCH, false);
		input_sync(ft->touch_dev);
		return IRQ_HANDLED;
	}

	ft8203_emit_frame(ft, frame);
	return IRQ_HANDLED;
}

/* ------------------------------------------------------------------ */
/* Calibration sysfs                                                  */
/*                                                                     */
/* The three retail panel/touch variants of this tablet can't be told  */
/* apart from the host side, so these let the right axis flips and     */
/* digitizer span be found live on a given unit before being written   */
/* back into its DT.                                                   */
/* ------------------------------------------------------------------ */

#define FT_BOOL_ATTR(name, field)						\
static ssize_t name##_show(struct device *dev, struct device_attribute *a,	\
			    char *buf)						\
{										\
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));		\
	return sysfs_emit(buf, "%d\n", ft->field);				\
}										\
static ssize_t name##_store(struct device *dev, struct device_attribute *a,	\
			     const char *buf, size_t count)			\
{										\
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));		\
	bool v;									\
	int rc = kstrtobool(buf, &v);						\
	if (rc)									\
		return rc;							\
	ft->field = v;								\
	return count;								\
}										\
static DEVICE_ATTR_RW(name)

#define FT_SPAN_ATTR(name, field)						\
static ssize_t name##_show(struct device *dev, struct device_attribute *a,	\
			    char *buf)						\
{										\
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));		\
	return sysfs_emit(buf, "%u\n", ft->field);				\
}										\
static ssize_t name##_store(struct device *dev, struct device_attribute *a,	\
			     const char *buf, size_t count)			\
{										\
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));		\
	u16 v;									\
	int rc = kstrtou16(buf, 0, &v);					\
	if (rc)									\
		return rc;							\
	if (v < 100 || v > 8192)						\
		return -EINVAL;							\
	ft->field = v;								\
	return count;								\
}										\
static DEVICE_ATTR_RW(name)

FT_BOOL_ATTR(flip_x, flip_x);
FT_BOOL_ATTR(flip_y, flip_y);
FT_SPAN_ATTR(digitizer_w, digitizer_w);
FT_SPAN_ATTR(digitizer_h, digitizer_h);

static ssize_t last_point_show(struct device *dev, struct device_attribute *a,
				char *buf)
{
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%u %u\n", ft->last_point_x, ft->last_point_y);
}
static DEVICE_ATTR_RO(last_point);

static struct attribute *ft8203_cal_attrs[] = {
	&dev_attr_flip_x.attr,
	&dev_attr_flip_y.attr,
	&dev_attr_digitizer_w.attr,
	&dev_attr_digitizer_h.attr,
	&dev_attr_last_point.attr,
	NULL,
};

static const struct attribute_group ft8203_cal_group = {
	.name = "calibration",
	.attrs = ft8203_cal_attrs,
};

static void ft8203_drop_cal_group(void *data)
{
	struct spi_device *spi = data;

	sysfs_remove_group(&spi->dev.kobj, &ft8203_cal_group);
}

/* ------------------------------------------------------------------ */
/* Probe / PM                                                         */
/* ------------------------------------------------------------------ */

static int ft8203_probe(struct spi_device *spi)
{
	struct ft8203_touch *ft;
	struct input_dev *touch_dev;
	u8 id_hi, id_lo;
	int rc;

	ft = devm_kzalloc(&spi->dev, sizeof(*ft), GFP_KERNEL);
	if (!ft)
		return -ENOMEM;

	ft->spi = spi;
	spi_set_drvdata(spi, ft);
	mutex_init(&ft->bus_lock);
	device_init_wakeup(&spi->dev, true);

	spi->mode = SPI_MODE_0;
	spi->bits_per_word = 8;
	spi->max_speed_hz = 10000000;
	rc = spi_setup(spi);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "spi_setup failed\n");

	ft->txbuf = devm_kzalloc(&spi->dev, FT_BLOCK_MAX + 9, GFP_KERNEL);
	ft->rxbuf = devm_kzalloc(&spi->dev, FT_BLOCK_MAX + 9, GFP_KERNEL);
	if (!ft->txbuf || !ft->rxbuf)
		return -ENOMEM;

	ft->reset_gpio = devm_gpiod_get_optional(&spi->dev, "reset", GPIOD_OUT_LOW);
	if (IS_ERR(ft->reset_gpio))
		return dev_err_probe(&spi->dev, PTR_ERR(ft->reset_gpio),
				      "no usable reset gpio\n");

	rc = ft8203_boot_firmware(ft);
	if (rc)
		return rc;

	mutex_lock(&ft->bus_lock);
	rc = ft8203_reg_read(ft, FT_CMD_CHIP_ID_HI, &id_hi, 1);
	if (!rc)
		rc = ft8203_reg_read(ft, FT_CMD_CHIP_ID_LO, &id_lo, 1);
	mutex_unlock(&ft->bus_lock);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "chip id readback failed\n");
	dev_info(&spi->dev, "FocalTech FT%02x%02x online\n", id_hi, id_lo);

	touch_dev = devm_input_allocate_device(&spi->dev);
	if (!touch_dev)
		return -ENOMEM;
	ft->touch_dev = touch_dev;
	touch_dev->name = "FocalTech FT8203 Touchscreen";
	touch_dev->id.bustype = BUS_SPI;
	touch_dev->dev.parent = &spi->dev;

	input_set_abs_params(touch_dev, ABS_MT_POSITION_X, 0, FT_PANEL_W - 1, 0, 0);
	input_set_abs_params(touch_dev, ABS_MT_POSITION_Y, 0, FT_PANEL_H - 1, 0, 0);
	input_set_capability(touch_dev, EV_KEY, BTN_TOUCH);

	/* touchscreen-inverted-x/-y (and swapped-x-y) from DT seed the live
	 * calibration knobs; reporting stays in native panel space and the
	 * compositor owns any landscape/portrait rotation on top of that. */
	touchscreen_parse_properties(touch_dev, true, &ft->axes);
	ft->flip_x = ft->axes.invert_x;
	ft->flip_y = ft->axes.invert_y;
	ft->digitizer_w = FT_DIGITIZER_W_DEFAULT;
	ft->digitizer_h = FT_DIGITIZER_H_DEFAULT;

	rc = sysfs_create_group(&spi->dev.kobj, &ft8203_cal_group);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "calibration sysfs failed\n");
	rc = devm_add_action_or_reset(&spi->dev, ft8203_drop_cal_group, spi);
	if (rc)
		return rc;

	rc = input_mt_init_slots(touch_dev, FT_MAX_CONTACTS,
				  INPUT_MT_DIRECT | INPUT_MT_DROP_UNUSED);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "mt slot init failed\n");

	ft->wake_dev = devm_input_allocate_device(&spi->dev);
	if (ft->wake_dev) {
		ft->wake_dev->name = "FT8203 wake key";
		ft->wake_dev->id.bustype = BUS_SPI;
		ft->wake_dev->dev.parent = &spi->dev;
		input_set_capability(ft->wake_dev, EV_KEY, KEY_WAKEUP);
	}

	rc = input_register_device(touch_dev);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "touch input registration failed\n");

	if (ft->wake_dev && input_register_device(ft->wake_dev))
		ft->wake_dev = NULL;

	rc = devm_request_threaded_irq(&spi->dev, spi->irq, NULL, ft8203_irq_thread,
					IRQF_ONESHOT | IRQF_TRIGGER_FALLING,
					"ft8203-touch", ft);
	if (rc)
		return dev_err_probe(&spi->dev, rc, "irq request failed\n");

	ft->panel_follower.funcs = &ft8203_follower_ops;
	INIT_DELAYED_WORK(&ft->follower_bind_work, ft8203_try_bind_follower);
	rc = devm_add_action_or_reset(&spi->dev, ft8203_cancel_bind_work,
				       &ft->follower_bind_work);
	if (rc)
		return rc;
	schedule_delayed_work(&ft->follower_bind_work, 0);

	return 0;
}

static int ft8203_resume(struct device *dev)
{
	struct ft8203_touch *ft = spi_get_drvdata(to_spi_device(dev));

	if (ft)
		ft8203_drain_pending_wake(ft);
	return 0;
}

static const struct dev_pm_ops ft8203_pm_ops = {
	.resume = ft8203_resume,
	.thaw = ft8203_resume,
	.restore = ft8203_resume,
};

static const struct of_device_id ft8203_of_match[] = {
	{ .compatible = "focaltech,ft8203" },
	{ }
};
MODULE_DEVICE_TABLE(of, ft8203_of_match);

static struct spi_driver ft8203_spi_driver = {
	.probe = ft8203_probe,
	.driver = {
		.name = "ft8203-touch",
		.of_match_table = ft8203_of_match,
		.pm = &ft8203_pm_ops,
	},
};
module_spi_driver(ft8203_spi_driver);

MODULE_DESCRIPTION("FocalTech FT8203 SPI touchscreen (Redmi Pad SE / xun)");
MODULE_LICENSE("GPL");
