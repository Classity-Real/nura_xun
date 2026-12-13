// SPDX-License-Identifier: GPL-2.0-only
/*
 * FocalTech FT8203 touchscreen on SPI.
 *
 * The controller boots into a ROM loader; the application firmware has to be
 * uploaded over SPI at probe time (the stock driver does the same). Frames are
 * then read from register 1 on the interrupt line. Every transaction is a
 * full-duplex SPI transfer: the status byte is at offset 3 and reads carry a
 * CRC-16/X-25 of the payload.
 *
 * Contacts are reported in native panel space (1200x1920). Axis invert/swap
 * come from DT via touchscreen_properties so portrait and landscape both
 * track the panel; the compositor owns rotation.
 */

#include <drm/drm_panel.h>
#include <linux/delay.h>
#include <linux/firmware.h>
#include <linux/gpio/consumer.h>
#include <linux/input.h>
#include <linux/input/mt.h>
#include <linux/input/touchscreen.h>
#include <linux/kstrtox.h>
#include <linux/module.h>
#include <linux/pm.h>
#include <linux/spi/spi.h>
#include <linux/sysfs.h>

#define FT8203_MAX_TOUCH		10
#define FT8203_FRAME_BYTES		90
#define FT8203_CHUNK			4096

/* The controller reports on a 1536x2400 grid, the panel is 1200x1920 */
#define FT8203_RAW_WIDTH		1536
#define FT8203_RAW_HEIGHT		2400

#define FT8203_FW_HUAXING		"focaltech_ts_fw_huaxing_ft8203.bin"
#define FT8203_FW_BOE			"focaltech_ts_fw_boe_ft8203.bin"

/* FocalTech gesture interface, as used by the vendor driver */
#define FT8203_REG_GESTURE_EN		0xd0
#define FT8203_REG_GESTURE_DATA		0xd3
#define FT8203_GESTURE_DATA_LEN		28
#define FT8203_GESTURE_DOUBLETAP	0x24

struct ft8203 {
	struct spi_device *spi;
	struct input_dev *input;
	struct gpio_desc *reset;
	struct mutex lock;		/* serializes transactions */
	u8 *tx;
	u8 *rx;
	struct input_dev *wake_input;
	bool gesture;
	/* True when the armed-gesture IRQ masked the line instead of reading
	 * the controller, leaving an event in the FIFO to drain on resume. */
	bool wake_masked;
	/* Spelled out once at probe from DT (touchscreen-inverted-*); the
	 * copies below are the ones kept in sync by sysfs. Report native
	 * panel space (1200x1920); compositor handles landscape vs portrait. */
	struct touchscreen_properties prop;
	/* Runtime calibration, seeded from DT at probe. Writable through
	 * sysfs so the correct mapping can be found on the tablet itself:
	 * tap a corner, read last_raw and flip the axis that lands wrong. */
	bool invert_x;
	bool invert_y;
	u16 raw_w;
	u16 raw_h;
	u16 last_raw_x;
	u16 last_raw_y;
	struct drm_panel_follower follower;
	struct delayed_work follower_work;
	int follower_tries;
};

static u16 ft8203_crc(const u8 *data, size_t length)
{
	u16 crc = 0xffff;
	size_t i;
	unsigned int bit;

	for (i = 0; i < length; i++) {
		crc ^= data[i];
		for (bit = 0; bit < 8; bit++)
			crc = (crc >> 1) ^ ((crc & 1) ? 0x8408 : 0);
	}
	return crc;
}

static int ft8203_exchange(struct ft8203 *ts, size_t length, bool read,
			   size_t payload)
{
	struct spi_transfer xfer = {
		.tx_buf = ts->tx,
		.rx_buf = ts->rx,
		.len = length,
	};
	int ret = -EIO;
	unsigned int attempt;

	for (attempt = 0; attempt < 3; attempt++) {
		memset(ts->rx, 0, length);
		ret = spi_sync_transfer(ts->spi, &xfer, 1);
		usleep_range(150, 250);
		if (ret)
			continue;
		if (ts->rx[3] & 0xa0) {
			ret = -EIO;
			continue;
		}
		if (read) {
			u16 received = ts->rx[7 + payload] |
				       (ts->rx[8 + payload] << 8);

			if (ft8203_crc(ts->rx + 7, payload) != received) {
				ret = -EBADMSG;
				continue;
			}
		}
		return 0;
	}
	return ret;
}

static int ft8203_read(struct ft8203 *ts, u8 command, u8 *data, size_t length)
{
	int ret;

	memset(ts->tx, 0, length + 9);
	ts->tx[0] = command;
	ts->tx[1] = 0xa0;
	ts->tx[2] = length >> 8;
	ts->tx[3] = length;

	ret = ft8203_exchange(ts, length + 9, true, length);
	if (!ret)
		memcpy(data, ts->rx + 7, length);
	return ret;
}

static int ft8203_write(struct ft8203 *ts, u8 command, const u8 *data,
			size_t length)
{
	size_t total = length ? 7 + length : 4;

	if (length > FT8203_CHUNK)
		return -EINVAL;

	memset(ts->tx, 0, total);
	ts->tx[0] = command;
	ts->tx[2] = length >> 8;
	ts->tx[3] = length;
	if (length)
		memcpy(ts->tx + 7, data, length);

	return ft8203_exchange(ts, total, false, length);
}

static void ft8203_reset(struct ft8203 *ts)
{
	if (!ts->reset)
		return;

	gpiod_set_value_cansleep(ts->reset, 1);
	msleep(20);
	gpiod_set_value_cansleep(ts->reset, 0);
}

static u16 ft8203_firmware_ecc(const u8 *data, size_t length)
{
	u16 ecc = 0;
	size_t i;
	unsigned int bit;

	for (i = 0; i + 1 < length; i += 2) {
		ecc ^= ((u16)data[i] << 8) | data[i + 1];
		for (bit = 0; bit < 16; bit++)
			ecc = (ecc >> 1) ^ ((ecc & 1) ? 0x8408 : 0);
	}
	return ecc;
}

static int ft8203_upload(struct ft8203 *ts, const u8 *fw, size_t size)
{
	u8 rom[2];
	u8 status;
	u8 bytes[2];
	u8 request[6];
	unsigned int words, offset;
	size_t length;
	u16 expected, device;
	int ret;
	unsigned int attempt, i;

	if (size < 0x104)
		return -EINVAL;

	words = ((unsigned int)fw[0x100] << 8) | fw[0x101];
	if ((u16)(words + (((unsigned int)fw[0x102] << 8) | fw[0x103])) != 0xffff)
		return -EINVAL;
	length = (size_t)words * 2;
	if (length < 0x104 || length > 96 * 1024 || length > size)
		return -EINVAL;

	/* Get the ROM loader running */
	for (attempt = 0; attempt < 6; attempt++) {
		ft8203_reset(ts);
		msleep(150);
		ret = ft8203_write(ts, 0x55, NULL, 0);
		if (ret) {
			msleep(50);
			continue;
		}
		msleep(20);
		ret = ft8203_read(ts, 0x90, rom, sizeof(rom));
		dev_info(&ts->spi->dev, "rom probe %u: ret=%d id=%02x%02x\n",
			attempt, ret, rom[0], rom[1]);
		/* FT8203 revisions expose different low ROM-ID bytes. The
		 * controller family byte is stable; reject only a failed read or
		 * a response from a different family. */
		if (!ret && rom[0] == 0x82)
			break;
		ret = -ENODEV;
	}
	if (ret)
		return ret;

	for (offset = 0; offset < length; offset += FT8203_CHUNK) {
		size_t count = min_t(size_t, length - offset, FT8203_CHUNK);
		u8 address[3] = { offset >> 16, offset >> 8, offset };

		ret = ft8203_write(ts, 0xad, address, sizeof(address));
		if (ret)
			return ret;
		ret = ft8203_write(ts, 0xae, fw + offset, count);
		if (ret)
			return ret;
	}

	memset(request, 0, sizeof(request));
	request[3] = length >> 16;
	request[4] = length >> 8;
	request[5] = length;
	ret = ft8203_write(ts, 0xcc, request, sizeof(request));
	if (ret)
		return ret;

	msleep(20);
	status = 0;
	for (attempt = 0; attempt < 100; attempt++) {
		ret = ft8203_read(ts, 0xce, &status, 1);
		if (ret)
			return ret;
		if (status == 0xa5)
			break;
		usleep_range(1000, 2000);
	}
	if (status != 0xa5)
		return -ETIMEDOUT;

	ret = ft8203_read(ts, 0xcd, bytes, sizeof(bytes));
	if (ret)
		return ret;
	expected = ft8203_firmware_ecc(fw, length);
	device = ((u16)bytes[0] << 8) | bytes[1];
	if (expected != device)
		return -EBADMSG;

	ret = ft8203_write(ts, 0x08, NULL, 0);
	if (ret)
		return ret;
	msleep(210);

	return 0;
}

static int ft8203_load_firmware(struct ft8203 *ts)
{
	const struct firmware *fw = NULL;
	const char *name = NULL;
	int ret, i;

	if (!device_property_read_string(&ts->spi->dev, "firmware-name", &name))
		ret = request_firmware(&fw, name, &ts->spi->dev);
	else
		ret = request_firmware(&fw, FT8203_FW_HUAXING, &ts->spi->dev);
	if (ret && (!name || strcmp(name, FT8203_FW_BOE)))
		ret = request_firmware(&fw, FT8203_FW_BOE, &ts->spi->dev);
	if (ret)
		return dev_err_probe(&ts->spi->dev, ret,
				     "touch firmware not found\n");

	/* the ROM loader is happier at a low clock */
	ts->spi->max_speed_hz = 1000000;
	spi_setup(ts->spi);

	for (ret = 0, i = 0; i < 3; i++) {
		mutex_lock(&ts->lock);
		ret = ft8203_upload(ts, fw->data, fw->size);
		mutex_unlock(&ts->lock);
		if (!ret)
			break;
		dev_info(&ts->spi->dev, "upload attempt %d failed: %d\n",
			 i, ret);
		msleep(100);
	}
	release_firmware(fw);

	ts->spi->max_speed_hz = 10000000;
	spi_setup(ts->spi);

	if (ret) {
		dev_err(&ts->spi->dev, "firmware upload failed: %d\n", ret);
		return ret;
	}
	return 0;
}

/*
 * Gesture mode: the controller scans at a low rate and only reports gestures
 * (the vendor driver enables every gesture type).  It is entered while the
 * panel is off and left on the first double tap or when the panel comes back.
 */
static int ft8203_gesture_enter(struct ft8203 *ts)
{
	static const u8 regs[] = { 0xd1, 0xd2, 0xd5, 0xd6, 0xd7, 0xd8 };
	u8 on = 1, state = 0;
	int ret, i;

	mutex_lock(&ts->lock);
	for (i = 0; i < ARRAY_SIZE(regs); i++)
		ft8203_write(ts, regs[i], &on, 1);
	ret = ft8203_write(ts, FT8203_REG_GESTURE_EN, &on, 1);
	if (!ret)
		ret = ft8203_read(ts, FT8203_REG_GESTURE_EN, &state, 1);
	mutex_unlock(&ts->lock);

	if (ret || state != 1) {
		dev_info(&ts->spi->dev, "gesture mode unavailable: %d/%u\n",
			 ret, state);
		return ret ? ret : -EOPNOTSUPP;
	}

	if (device_may_wakeup(&ts->spi->dev))
		enable_irq_wake(ts->spi->irq);

	ts->gesture = true;
	dev_dbg(&ts->spi->dev, "gesture mode on\n");
	return 0;
}

static int ft8203_gesture_exit(struct ft8203 *ts)
{
	u8 off = 0;
	int ret = 0;

	if (!ts->gesture)
		return 0;

	mutex_lock(&ts->lock);
	ret = ft8203_write(ts, FT8203_REG_GESTURE_EN, &off, 1);
	mutex_unlock(&ts->lock);

	if (device_may_wakeup(&ts->spi->dev))
		disable_irq_wake(ts->spi->irq);

	ts->gesture = false;
	return ret;
}

static bool ft8203_handle_gesture(struct ft8203 *ts);

/* A wake gesture masks the IRQ from the threaded handler and leaves the
 * event in the controller FIFO. Normally ->resume() drains it and unmasks
 * the line. But on xun a suspend attempt can be aborted by another device
 * (EBUSY) after the panel follower already put the chip in gesture mode:
 * the PM core never calls our ->resume(), while the panel is re-enabled and
 * the touch stays dead. Unmask from that path too. */
static void ft8203_unmask_wake(struct ft8203 *ts)
{
	if (!ts->wake_masked)
		return;

	ft8203_handle_gesture(ts);
	ts->wake_masked = false;
	enable_irq(ts->spi->irq);
}

static int ft8203_panel_enabled(struct drm_panel_follower *follower)
{
	struct ft8203 *ts = container_of(follower, struct ft8203, follower);
	int ret;

	ft8203_unmask_wake(ts);

	if (ts->gesture)
		dev_dbg(&ts->spi->dev, "gesture mode off\n");
	ret = ft8203_gesture_exit(ts);
	return ret;
}

static int ft8203_panel_disabling(struct drm_panel_follower *follower)
{
	struct ft8203 *ts = container_of(follower, struct ft8203, follower);

	return ft8203_gesture_enter(ts);
}

static const struct drm_panel_follower_funcs ft8203_follower_funcs = {
	.panel_enabled = ft8203_panel_enabled,
	.panel_disabling = ft8203_panel_disabling,
};

/* The panel is probed after the touch controller; retry the link until then. */
static void ft8203_follower_work(struct work_struct *work)
{
	struct ft8203 *ts = container_of(work, struct ft8203,
					 follower_work.work);
	int ret;

	ret = devm_drm_panel_add_follower(&ts->spi->dev, &ts->follower);
	if (ret == -EPROBE_DEFER && ++ts->follower_tries < 30) {
		schedule_delayed_work(&ts->follower_work,
				      msecs_to_jiffies(1000));
		return;
	}
	if (ret && ret != -ENODEV)
		dev_info(&ts->spi->dev, "not following a panel: %d\n", ret);
}

static void ft8203_cancel_follower(void *data)
{
	cancel_delayed_work_sync(data);
}

/* Read and report a pending gesture, leaving gesture mode as it is. */
static bool ft8203_handle_gesture(struct ft8203 *ts)
{
	u8 data[FT8203_GESTURE_DATA_LEN];
	int ret;

	mutex_lock(&ts->lock);
	ret = ft8203_read(ts, FT8203_REG_GESTURE_DATA, data, sizeof(data));
	mutex_unlock(&ts->lock);

	if (ret || data[0] != FT8203_GESTURE_DOUBLETAP)
		return false;

	dev_dbg(&ts->spi->dev, "double tap\n");

	if (ts->wake_input) {
		input_report_key(ts->wake_input, KEY_WAKEUP, 1);
		input_sync(ts->wake_input);
		input_report_key(ts->wake_input, KEY_WAKEUP, 0);
		input_sync(ts->wake_input);
	}

	input_report_key(ts->input, KEY_WAKEUP, 1);
	input_report_key(ts->input, KEY_WAKEUP, 0);
	input_mt_slot(ts->input, 0);
	input_mt_report_slot_state(ts->input, MT_TOOL_FINGER, true);
	input_report_abs(ts->input, ABS_MT_POSITION_X, 600);
	input_report_abs(ts->input, ABS_MT_POSITION_Y, 960);
	input_report_key(ts->input, BTN_TOUCH, 1);
	input_mt_sync_frame(ts->input);
	input_sync(ts->input);
	usleep_range(20000, 30000);
	input_mt_slot(ts->input, 0);
	input_mt_report_slot_state(ts->input, MT_TOOL_FINGER, false);
	input_report_key(ts->input, BTN_TOUCH, 0);
	input_mt_sync_frame(ts->input);
	input_sync(ts->input);

	return true;
}

static bool ft8203_report_gesture(struct ft8203 *ts)
{
	bool handled = ft8203_handle_gesture(ts);

	ft8203_gesture_exit(ts);
	return handled;
}

static void ft8203_report(struct ft8203 *ts, const u8 *buf)
{
	struct input_dev *input = ts->input;
	unsigned int points = buf[1] & 0x0f;
	bool touch = false;
	unsigned int i;

	if (points > FT8203_MAX_TOUCH)
		return;

	/* Only parse the valid contact records; input_mt_sync_frame() retires
	 * the other slots (avoids phantom touches from stale slot bytes). */
	for (i = 0; i < points; i++) {
		const u8 *p = &buf[2 + i * 6];
		unsigned int event = p[0] >> 6;
		unsigned int id = p[2] >> 4;
		unsigned int x, y;

		if (id >= FT8203_MAX_TOUCH)
			break;

		input_mt_slot(input, id);

		if (event == 1 || (p[0] & 0x10)) {
			input_mt_report_slot_state(input, MT_TOOL_FINGER, false);
			continue;
		}
		if (event != 0 && event != 2)
			continue;

		x = ((p[0] & 0x0f) << 8) | p[1];
		y = ((p[2] & 0x0f) << 8) | p[3];
		/* Keep the untransformed point readable from sysfs while
		 * calibrating: tap a corner and read last_raw. */
		ts->last_raw_x = x;
		ts->last_raw_y = y;
		/*
		 * Controller grid is ~1536x2400 (overridable at runtime).
		 * Scale into the panel's native portrait pixels (1200x1920),
		 * then apply the axis flips. Do not bake landscape rotation
		 * here: INPUT_MT_DIRECT lets libinput / the compositor follow
		 * panel orientation and user rotation.
		 */
		if (x >= ts->raw_w || y >= ts->raw_h)
			continue;

		touch = true;
		input_mt_report_slot_state(input, MT_TOOL_FINGER, true);
		x = (u32)x * 1200 / ts->raw_w;
		y = (u32)y * 1920 / ts->raw_h;
		if (x > 1199)
			x = 1199;
		if (y > 1919)
			y = 1919;
		if (ts->invert_x)
			x = 1199 - x;
		if (ts->invert_y)
			y = 1919 - y;
		input_report_abs(input, ABS_MT_POSITION_X, x);
		input_report_abs(input, ABS_MT_POSITION_Y, y);
	}

	input_report_key(input, BTN_TOUCH, touch);
	input_mt_sync_frame(input);
	input_sync(input);
}

static irqreturn_t ft8203_irq(int irq, void *dev_id)
{
	struct ft8203 *ts = dev_id;
	u8 buf[FT8203_FRAME_BYTES];
	int ret;

	if (ts->gesture) {
		/*
		 * A wake gesture fires this while the system is still
		 * suspended, where SPI is unreachable. Mask the line and leave
		 * the event in the FIFO; ft8203_resume() drains it once SPI
		 * is back (avoids IRQ storm / hung resume).
		 */
		disable_irq_nosync(irq);
		ts->wake_masked = true;
		return IRQ_HANDLED;
	}

	mutex_lock(&ts->lock);
	ret = ft8203_read(ts, 0x01, buf, sizeof(buf));
	mutex_unlock(&ts->lock);

	if (ret) {
		dev_dbg_ratelimited(&ts->spi->dev, "frame read failed: %d\n",
				    ret);
		return IRQ_HANDLED;
	}

	if (buf[1] != 0xff)
		dev_dbg_ratelimited(&ts->spi->dev,
				    "frame %*ph points=%u\n", 12, buf,
				    buf[1] & 0x0f);

	if (buf[1] == 0xff && buf[2] == 0xff && buf[3] == 0xff &&
	    buf[4] == 0xff && buf[5] == 0xff) {
		input_mt_sync_frame(ts->input);
		input_report_key(ts->input, BTN_TOUCH, false);
		input_sync(ts->input);
		return IRQ_HANDLED;
	}

	ft8203_report(ts, buf);
	return IRQ_HANDLED;
}

/* Runtime calibration knobs. The tablet is a one-off unit with no way to
 * inspect its panel wiring from the host, so the two axis flips and the raw
 * controller grid can be changed while running:
 *
 *   cat  /sys/bus/spi/devices/*/last_raw     # last raw point from a tap
 *   echo 1 > .../invert_x                    # flip that axis
 *
 * Whatever works can then be committed to the DT and the defaults here.
 */
static ssize_t invert_x_show(struct device *dev,
			     struct device_attribute *attr, char *buf)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%d\n", ts->invert_x);
}

static ssize_t invert_x_store(struct device *dev,
			      struct device_attribute *attr, const char *buf,
			      size_t count)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));
	bool value;
	int ret;

	ret = kstrtobool(buf, &value);
	if (ret)
		return ret;

	ts->invert_x = value;
	return count;
}

static ssize_t invert_y_show(struct device *dev,
			     struct device_attribute *attr, char *buf)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%d\n", ts->invert_y);
}

static ssize_t invert_y_store(struct device *dev,
			      struct device_attribute *attr, const char *buf,
			      size_t count)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));
	bool value;
	int ret;

	ret = kstrtobool(buf, &value);
	if (ret)
		return ret;

	ts->invert_y = value;
	return count;
}

static ssize_t raw_w_show(struct device *dev, struct device_attribute *attr,
			  char *buf)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%u\n", ts->raw_w);
}

static ssize_t raw_w_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));
	u16 value;
	int ret;

	ret = kstrtou16(buf, 0, &value);
	if (ret)
		return ret;
	if (value < 100 || value > 8192)
		return -EINVAL;

	ts->raw_w = value;
	return count;
}

static ssize_t raw_h_show(struct device *dev, struct device_attribute *attr,
			  char *buf)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%u\n", ts->raw_h);
}

static ssize_t raw_h_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));
	u16 value;
	int ret;

	ret = kstrtou16(buf, 0, &value);
	if (ret)
		return ret;
	if (value < 100 || value > 8192)
		return -EINVAL;

	ts->raw_h = value;
	return count;
}

static ssize_t last_raw_show(struct device *dev,
			     struct device_attribute *attr, char *buf)
{
	struct ft8203 *ts = spi_get_drvdata(to_spi_device(dev));

	return sysfs_emit(buf, "%u %u\n", ts->last_raw_x, ts->last_raw_y);
}

static DEVICE_ATTR_RW(invert_x);
static DEVICE_ATTR_RW(invert_y);
static DEVICE_ATTR_RW(raw_w);
static DEVICE_ATTR_RW(raw_h);
static DEVICE_ATTR_RO(last_raw);

static struct attribute *ft8203_attrs[] = {
	&dev_attr_invert_x.attr,
	&dev_attr_invert_y.attr,
	&dev_attr_raw_w.attr,
	&dev_attr_raw_h.attr,
	&dev_attr_last_raw.attr,
	NULL,
};

static const struct attribute_group ft8203_attr_group = {
	.attrs = ft8203_attrs,
};

static void ft8203_remove_sysfs(void *data)
{
	struct spi_device *spi = data;

	sysfs_remove_group(&spi->dev.kobj, &ft8203_attr_group);
}

static int ft8203_probe(struct spi_device *spi)
{
	struct ft8203 *ts;
	struct input_dev *input;
	u8 high, low;
	int ret;

	ts = devm_kzalloc(&spi->dev, sizeof(*ts), GFP_KERNEL);
	if (!ts)
		return -ENOMEM;

	ts->spi = spi;
	spi_set_drvdata(spi, ts);
	mutex_init(&ts->lock);
	device_init_wakeup(&spi->dev, true);

	spi->mode = SPI_MODE_0;
	spi->bits_per_word = 8;
	spi->max_speed_hz = 10000000;
	ret = spi_setup(spi);
	if (ret)
		return dev_err_probe(&spi->dev, ret, "spi_setup failed\n");

	ts->tx = devm_kzalloc(&spi->dev, FT8203_CHUNK + 9, GFP_KERNEL);
	ts->rx = devm_kzalloc(&spi->dev, FT8203_CHUNK + 9, GFP_KERNEL);
	if (!ts->tx || !ts->rx)
		return -ENOMEM;

	ts->reset = devm_gpiod_get_optional(&spi->dev, "reset",
					    GPIOD_OUT_LOW);
	if (IS_ERR(ts->reset))
		return dev_err_probe(&spi->dev, PTR_ERR(ts->reset),
				     "failed to get reset gpio\n");

	ret = ft8203_load_firmware(ts);
	if (ret)
		return ret;

	mutex_lock(&ts->lock);
	ret = ft8203_read(ts, 0xa3, &high, 1);
	if (!ret)
		ret = ft8203_read(ts, 0x9f, &low, 1);
	mutex_unlock(&ts->lock);
	if (ret) {
		dev_err(&spi->dev, "cannot read chip id: %d\n", ret);
		return ret;
	}
	dev_info(&spi->dev, "FT%02x%02x touchscreen\n", high, low);

	input = devm_input_allocate_device(&spi->dev);
	if (!input)
		return -ENOMEM;
	ts->input = input;
	input->name = "Focaltech FT8203 Touchscreen";
	input->id.bustype = BUS_SPI;
	input->dev.parent = &spi->dev;

	input_set_abs_params(input, ABS_MT_POSITION_X, 0, 1199, 0, 0);
	input_set_abs_params(input, ABS_MT_POSITION_Y, 0, 1919, 0, 0);
	input_set_capability(input, EV_KEY, BTN_TOUCH);
	/* Apply touchscreen-inverted-* / swapped-x-y from DT so portrait and
	 * landscape both track the panel without a driver-side rotation matrix. */
	touchscreen_parse_properties(input, true, &ts->prop);
	ts->invert_x = ts->prop.invert_x;
	ts->invert_y = ts->prop.invert_y;
	ts->raw_w = FT8203_RAW_WIDTH;
	ts->raw_h = FT8203_RAW_HEIGHT;

	ret = sysfs_create_group(&spi->dev.kobj, &ft8203_attr_group);
	if (ret)
		return dev_err_probe(&spi->dev, ret,
				     "failed to create calibration knobs\n");
	ret = devm_add_action_or_reset(&spi->dev, ft8203_remove_sysfs, spi);
	if (ret)
		return ret;

	ret = input_mt_init_slots(input, FT8203_MAX_TOUCH,
				  INPUT_MT_DIRECT | INPUT_MT_DROP_UNUSED);
	if (ret)
		return dev_err_probe(&spi->dev, ret,
				     "failed to init MT slots\n");

	ts->wake_input = devm_input_allocate_device(&spi->dev);
	if (ts->wake_input) {
		ts->wake_input->name = "FT8203 wake key";
		ts->wake_input->id.bustype = BUS_SPI;
		ts->wake_input->dev.parent = &spi->dev;
		input_set_capability(ts->wake_input, EV_KEY, KEY_WAKEUP);
	}

	ret = input_register_device(input);
	if (ret)
		return dev_err_probe(&spi->dev, ret,
				     "failed to register input\n");

	if (ts->wake_input) {
		ret = input_register_device(ts->wake_input);
		if (ret)
			ts->wake_input = NULL;
	}

	ret = devm_request_threaded_irq(&spi->dev, spi->irq, NULL,
					ft8203_irq,
					IRQF_ONESHOT | IRQF_TRIGGER_FALLING,
					"ft8203", ts);
	if (ret)
		return dev_err_probe(&spi->dev, ret,
				     "failed to request irq\n");

	ts->follower.funcs = &ft8203_follower_funcs;
	INIT_DELAYED_WORK(&ts->follower_work, ft8203_follower_work);
	devm_add_action_or_reset(&spi->dev, ft8203_cancel_follower,
				 &ts->follower_work);
	schedule_delayed_work(&ts->follower_work, 0);

	return 0;
}

static int ft8203_resume(struct device *dev)
{
	struct spi_device *spi = to_spi_device(dev);
	struct ft8203 *ts = spi_get_drvdata(spi);

	if (ts)
		ft8203_unmask_wake(ts);

	return 0;
}

static const struct dev_pm_ops ft8203_pm_ops = {
	.resume = ft8203_resume,
	.thaw = ft8203_resume,
	.restore = ft8203_resume,
};

static const struct of_device_id ft8203_of_match[] = {
	{ .compatible = "focaltech,ft8203" },
	{ /* sentinel */ }
};
MODULE_DEVICE_TABLE(of, ft8203_of_match);

static struct spi_driver ft8203_driver = {
	.probe = ft8203_probe,
	.driver = {
		.name = "ft8203-spi",
		.of_match_table = ft8203_of_match,
		.pm = &ft8203_pm_ops,
	},
};
module_spi_driver(ft8203_driver);

MODULE_AUTHOR("Redmi Pad SE bring-up");
MODULE_DESCRIPTION("FocalTech FT8203 SPI touchscreen");
MODULE_LICENSE("GPL");
