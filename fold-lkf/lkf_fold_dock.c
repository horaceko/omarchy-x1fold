// SPDX-License-Identifier: GPL-2.0
/*
 * ThinkPad X1 Fold (Gen 1): report whether the keyboard lies on the lower half of the screen.
 *
 * The firmware describes this as \_SB.DEVD (_HID LEN009E, SSDT "LEN009E"):
 *   GDST  reads the EC-Lite field KBDT (offset 0x162 bit 1) over the ISH and returns DOST
 *         (0 when KBDT is 1, else 1);
 *   GDSZ  returns {x, y, w, h}, the panel area left visible (panel coordinates; the panel
 *         is mounted upside down, so y = 1006 is 1006 rows from the physical bottom).
 * When the ISH reports a change, the EC-Lite _DSM event 0x2B refreshes DOST and does
 * Notify(DEVD, 1). The EC-Lite (\_SB.ECLT) only works once intel_ishtp_eclite is up
 * (ECLA = 1); before that GDST returns a stale default, so it isn't trusted.
 *
 * sysfs (on the LEN009E:00 platform device):
 *   docked     1 = keyboard on the screen, 0 = not, -1 = unknown (EC-Lite not up yet).
 *              Pollable (POLLPRI) and a KOBJ_CHANGE uevent is sent on every change.
 *   half_area  "x y w h" from GDSZ, in panel pixels.
 * Input switch "Lenovo X1 Fold keyboard dock" (EV_SW SW_TABLET_MODE): 1 = keyboard on the
 *   screen. Starts at 0 and follows every change of docked, so a compositor can react at once
 *   (Hyprland: bind "switch:on:Lenovo X1 Fold keyboard dock"). SW_TABLET_MODE rather than
 *   SW_DOCK because libinput (and so Hyprland) only passes on lid and tablet-mode switches.
 */
#include <linux/acpi.h>
#include <linux/input.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/workqueue.h>

#define LKF_RETRY_MS	1000
#define LKF_RETRIES	120	/* the EC-Lite comes up ~15 s after boot */
#define LKF_GDST_TRIES	10	/* GDST can fail while the ISH wakes up */
#define LKF_RESUME_MS	2000	/* the ISH needs a moment after s2idle */

struct lkf_dock {
	struct device *dev;
	struct input_dev *input;
	struct acpi_device *adev;
	struct delayed_work work;
	struct mutex lock;
	int docked;		/* -1 unknown */
	int retries;
	int gdst_tries;
	u64 area[4];
	bool have_area;
};

static bool lkf_eclite_up(void)
{
	unsigned long long ecla;

	return ACPI_SUCCESS(acpi_evaluate_integer(NULL, "\\_SB.ECLT.ECLA", NULL, &ecla)) &&
	       ecla;
}

static void lkf_read_area(struct lkf_dock *d)
{
	struct acpi_buffer buf = { ACPI_ALLOCATE_BUFFER, NULL };
	union acpi_object *obj;
	int i;

	if (ACPI_FAILURE(acpi_evaluate_object(d->adev->handle, "GDSZ", NULL, &buf)))
		return;
	obj = buf.pointer;
	if (obj && obj->type == ACPI_TYPE_PACKAGE && obj->package.count == 4) {
		for (i = 0; i < 4; i++) {
			if (obj->package.elements[i].type != ACPI_TYPE_INTEGER)
				goto out;
			d->area[i] = obj->package.elements[i].integer.value;
		}
		d->have_area = true;
	}
out:
	kfree(buf.pointer);
}

static void lkf_update(struct work_struct *work)
{
	struct lkf_dock *d = container_of(to_delayed_work(work), struct lkf_dock, work);
	unsigned long long dost;
	int docked, old;

	if (!lkf_eclite_up()) {
		if (d->retries-- > 0)
			schedule_delayed_work(&d->work, msecs_to_jiffies(LKF_RETRY_MS));
		else
			dev_warn(d->dev, "EC-Lite not available, dock state unknown\n");
		return;
	}

	if (ACPI_FAILURE(acpi_evaluate_integer(d->adev->handle, "GDST", NULL, &dost))) {
		/* Keep the old state meanwhile; retry until the ISH answers. */
		if (d->gdst_tries-- > 0)
			schedule_delayed_work(&d->work, msecs_to_jiffies(LKF_RETRY_MS));
		else
			dev_warn(d->dev, "GDST keeps failing, dock state may be stale\n");
		return;
	}
	docked = dost != 0;	/* DOST 1 <=> KBDT 0 <=> keyboard on the screen (verified) */

	mutex_lock(&d->lock);
	old = d->docked;
	d->docked = docked;
	mutex_unlock(&d->lock);

	if (old != docked) {
		dev_info(d->dev, "keyboard %s the screen (DOST %llu)\n",
			 docked ? "on" : "off", dost);
		input_report_switch(d->input, SW_TABLET_MODE, docked);
		input_sync(d->input);
		sysfs_notify(&d->dev->kobj, NULL, "docked");
		kobject_uevent(&d->dev->kobj, KOBJ_CHANGE);
	}
}

static void lkf_schedule(struct lkf_dock *d, unsigned int delay_ms)
{
	d->retries = LKF_RETRIES;
	d->gdst_tries = LKF_GDST_TRIES;
	mod_delayed_work(system_wq, &d->work, msecs_to_jiffies(delay_ms));
}

static void lkf_notify(acpi_handle handle, u32 event, void *data)
{
	struct lkf_dock *d = data;

	dev_dbg(d->dev, "notify 0x%x\n", event);
	lkf_schedule(d, 0);
}

static ssize_t docked_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct lkf_dock *d = dev_get_drvdata(dev);
	int docked;

	mutex_lock(&d->lock);
	docked = d->docked;
	mutex_unlock(&d->lock);
	return sysfs_emit(buf, "%d\n", docked);
}
static DEVICE_ATTR_RO(docked);

static ssize_t half_area_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct lkf_dock *d = dev_get_drvdata(dev);

	if (!d->have_area)
		return -ENODATA;
	return sysfs_emit(buf, "%llu %llu %llu %llu\n",
			  d->area[0], d->area[1], d->area[2], d->area[3]);
}
static DEVICE_ATTR_RO(half_area);

static struct attribute *lkf_attrs[] = {
	&dev_attr_docked.attr,
	&dev_attr_half_area.attr,
	NULL
};
ATTRIBUTE_GROUPS(lkf);

static int lkf_probe(struct platform_device *pdev)
{
	struct lkf_dock *d;
	int ret;

	d = devm_kzalloc(&pdev->dev, sizeof(*d), GFP_KERNEL);
	if (!d)
		return -ENOMEM;
	d->dev = &pdev->dev;
	d->adev = ACPI_COMPANION(&pdev->dev);
	if (!d->adev)
		return -ENODEV;
	d->docked = -1;
	mutex_init(&d->lock);
	INIT_DELAYED_WORK(&d->work, lkf_update);
	lkf_read_area(d);
	platform_set_drvdata(pdev, d);

	d->input = devm_input_allocate_device(&pdev->dev);
	if (!d->input)
		return -ENOMEM;
	d->input->name = "Lenovo X1 Fold keyboard dock";
	d->input->phys = "LEN009E/input0";
	d->input->id.bustype = BUS_HOST;
	input_set_capability(d->input, EV_SW, SW_TABLET_MODE);
	input_report_switch(d->input, SW_TABLET_MODE, 0);	/* unknown counts as off */
	input_sync(d->input);
	ret = input_register_device(d->input);
	if (ret)
		return ret;

	ret = acpi_dev_install_notify_handler(d->adev, ACPI_SYSTEM_NOTIFY, lkf_notify, d);
	if (ret)
		return ret;
	lkf_schedule(d, 0);
	return 0;
}

static void lkf_remove(struct platform_device *pdev)
{
	struct lkf_dock *d = platform_get_drvdata(pdev);

	acpi_dev_remove_notify_handler(d->adev, ACPI_SYSTEM_NOTIFY, lkf_notify);
	cancel_delayed_work_sync(&d->work);
}

static int lkf_resume(struct device *dev)
{
	/* The keyboard may have moved while asleep; the firmware's own resume-time read fails. */
	lkf_schedule(dev_get_drvdata(dev), LKF_RESUME_MS);
	return 0;
}
static DEFINE_SIMPLE_DEV_PM_OPS(lkf_pm, NULL, lkf_resume);

static const struct acpi_device_id lkf_ids[] = {
	{ "LEN009E" },
	{ }
};
MODULE_DEVICE_TABLE(acpi, lkf_ids);

static struct platform_driver lkf_driver = {
	.probe = lkf_probe,
	.remove = lkf_remove,
	.driver = {
		.name = "lkf-fold-dock",
		.acpi_match_table = lkf_ids,
		.dev_groups = lkf_groups,
		.pm = pm_sleep_ptr(&lkf_pm),
	},
};
module_platform_driver(lkf_driver);

MODULE_DESCRIPTION("ThinkPad X1 Fold keyboard-on-screen detection");
MODULE_LICENSE("GPL");
