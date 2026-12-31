// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
 */

#include <linux/kernel.h>
#include <linux/usb/typec_altmode.h>
#include <linux/usb/typec_mux.h>
#include <linux/module.h>
#include <linux/regmap.h>
#include <linux/i2c.h>
#include <linux/mutex.h>
#include <linux/usb/typec.h>
#include <linux/soc/qcom/fsa4480-i2c.h>
#include <linux/qti-regmap-debugfs.h>
#include <linux/notifier.h>
#include <linux/delay.h>
#include <linux/property.h>
#include <linux/atomic.h>

/*
 * Oplus charging protocol <-> Type-C audio switch (DPDM/fast-charge) bridge.
 * The vendor charger (oplus_chg_v2) asks the FSA4480-compatible switch to route
 * the USB D+/D- pair either to the SoC DPDM (normal charger) or to the
 * dedicated fast-charge D+/D- pins (UFCS / VOOC / SVOOC).  Without this
 * consumer registered on the chg_glink notifier chain, UFCS/SVOOC handshakes
 * time out and charging falls back to DCP.
 */
int register_chg_glink_notifier(struct notifier_block *nb);
int unregister_chg_glink_notifier(struct notifier_block *nb);

#define FSA4480_I2C_NAME	"fsa4480-driver"

#define FSA4480_DEVICE_ID       0x00
#define FSA4480_SWITCH_SETTINGS 0x04
#define FSA4480_SWITCH_CONTROL  0x05
#define FSA4480_SWITCH_STATUS0  0x06
#define FSA4480_SWITCH_STATUS1  0x07
#define FSA4480_SLOW_L          0x08
#define FSA4480_SLOW_R          0x09
#define FSA4480_SLOW_MIC        0x0A
#define FSA4480_SLOW_SENSE      0x0B
#define FSA4480_SLOW_GND        0x0C
#define FSA4480_DELAY_L_R       0x0D
#define FSA4480_DELAY_L_MIC     0x0E
#define FSA4480_DELAY_L_SENSE   0x0F
#define FSA4480_DELAY_L_AGND    0x10
#define FSA4480_RESET           0x1E

enum fsa4480_vendor {
	FSA4480_VENDOR_FSA4480 = 0,
	FSA4480_VENDOR_HL5280,
	FSA4480_VENDOR_DIO4480,
	FSA4480_VENDOR_WAS4783,
	FSA4480_VENDOR_DIO4483,
};

/* keep in sync with oplus_chg_audio_switch.h */
#define TYPEC_AUDIO_SWITCH_STATE_DPDM		0x0
#define TYPEC_AUDIO_SWITCH_STATE_FAST_CHG	0x1
#define TYPEC_AUDIO_SWITCH_STATE_AUDIO		0x2
#define TYPEC_AUDIO_SWITCH_STATE_UNKNOW		0x4
#define TYPEC_AUDIO_SWITCH_STATE_SUPPORT	0x10
#define TYPEC_AUDIO_SWITCH_STATE_INVALID_PARAM	0x200

#define FSA4480_GET_BITS(v, i, w) (((v) >> (i)) & ((1u << (w)) - 1))

struct fsa4480_priv {
	struct regmap *regmap;
	struct device *dev;
	struct typec_mux_dev *mux;
	atomic_t usbc_mode;
	struct work_struct usbc_analog_work;
	struct blocking_notifier_head fsa4480_notifier;
	struct mutex notification_lock;
	struct mutex noti_lock;
	struct notifier_block chg_nb;
	unsigned int usb_protocal;
	unsigned int switch_to_fast_charger;
	unsigned int vendor;
	bool chg_registered;
};

struct fsa4480_reg_val {
	u16 reg;
	u8 val;
};

static const struct regmap_config fsa4480_regmap_config = {
	.reg_bits = 8,
	.val_bits = 8,
	.max_register = FSA4480_RESET,
};

static const struct fsa4480_reg_val fsa_reg_i2c_defaults[] = {
	{FSA4480_SLOW_L, 0x00},
	{FSA4480_SLOW_R, 0x00},
	{FSA4480_SLOW_MIC, 0x00},
	{FSA4480_SLOW_SENSE, 0x00},
	{FSA4480_SLOW_GND, 0x00},
	{FSA4480_DELAY_L_R, 0x00},
	{FSA4480_DELAY_L_MIC, 0x00},
	{FSA4480_DELAY_L_SENSE, 0x00},
	{FSA4480_DELAY_L_AGND, 0x09},
	{FSA4480_SWITCH_SETTINGS, 0x98},
};

static void fsa4480_usbc_update_settings(struct fsa4480_priv *fsa_priv,
		u32 switch_control, u32 switch_enable)
{
	u32 prev_control, prev_enable;

	if (!fsa_priv->regmap) {
		dev_err(fsa_priv->dev, "%s: regmap invalid\n", __func__);
		return;
	}

	regmap_read(fsa_priv->regmap, FSA4480_SWITCH_CONTROL, &prev_control);
	regmap_read(fsa_priv->regmap, FSA4480_SWITCH_SETTINGS, &prev_enable);
	if (prev_control == switch_control && prev_enable == switch_enable) {
		dev_dbg(fsa_priv->dev, "%s: settings unchanged\n", __func__);
		return;
	}

	regmap_write(fsa_priv->regmap, FSA4480_SWITCH_SETTINGS, 0x80);
	regmap_write(fsa_priv->regmap, FSA4480_SWITCH_CONTROL, switch_control);
	/* FSA4480 chip hardware requirement */
	usleep_range(50, 55);
	regmap_write(fsa_priv->regmap, FSA4480_SWITCH_SETTINGS, switch_enable);
}

static int fsa4480_usbc_mux_set(struct typec_mux_dev *mux,
				 struct typec_mux_state *state)
{
	struct fsa4480_priv *fsa_priv = typec_mux_get_drvdata(mux);
	enum typec_accessory acc;

	if (!fsa_priv)
		return -EINVAL;

	if (!fsa_priv->dev)
		return -EINVAL;

	if (state->mode == TYPEC_MODE_AUDIO)
		acc = TYPEC_ACCESSORY_AUDIO;
	else if (state->mode == TYPEC_MODE_DEBUG)
		acc = TYPEC_ACCESSORY_DEBUG;
	else
		acc = TYPEC_ACCESSORY_NONE;

	dev_dbg(fsa_priv->dev, "%s: USB change event received, supply mode %d, usbc mode %d, expected %d\n",
			__func__, acc, fsa_priv->usbc_mode.counter,
			TYPEC_ACCESSORY_AUDIO);

	if (acc == TYPEC_ACCESSORY_DEBUG)
		return 0;

	if (atomic_read(&(fsa_priv->usbc_mode)) != acc) {
		atomic_set(&(fsa_priv->usbc_mode), acc);
		dev_dbg(fsa_priv->dev, "%s: queueing usbc_analog_work\n", __func__);

		pm_stay_awake(fsa_priv->dev);
		queue_work(system_freezable_wq, &fsa_priv->usbc_analog_work);
	}

	return 0;
}

static int fsa4480_usbc_analog_setup_switches(struct fsa4480_priv *fsa_priv)
{
	int rc = 0;
	int mode;
	struct device *dev;

	if (!fsa_priv)
		return -EINVAL;
	dev = fsa_priv->dev;
	if (!dev)
		return -EINVAL;

	mutex_lock(&fsa_priv->notification_lock);
	/* get latest mode again within locked context */
	mode = atomic_read(&(fsa_priv->usbc_mode));

	dev_dbg(dev, "%s: setting GPIOs active = %d\n",
		__func__, mode != TYPEC_ACCESSORY_NONE);

	switch (mode) {
	/* add all modes FSA should notify for in here */
	case TYPEC_ACCESSORY_AUDIO:
		/* activate switches */
		fsa4480_usbc_update_settings(fsa_priv, 0x00, 0x9F);

		/* notify call chain on event */
		blocking_notifier_call_chain(&fsa_priv->fsa4480_notifier,
					     mode, NULL);
		break;
	case TYPEC_ACCESSORY_NONE:
		/* notify call chain on event */
		blocking_notifier_call_chain(&fsa_priv->fsa4480_notifier,
				TYPEC_ACCESSORY_NONE, NULL);

		/* deactivate switches */
		fsa4480_usbc_update_settings(fsa_priv, 0x18, 0x98);
		break;
	default:
		/* ignore other usb connection modes */
		break;
	}

	mutex_unlock(&fsa_priv->notification_lock);
	return rc;
}

/*
 * fsa4480_reg_notifier - register notifier block with fsa driver
 *
 * @nb - notifier block of fsa4480
 * @node - phandle node to fsa4480 device
 *
 * Returns 0 on success, or error code
 */
int fsa4480_reg_notifier(struct notifier_block *nb,
			 struct device_node *node)
{
	int rc = 0;
	struct i2c_client *client = of_find_i2c_device_by_node(node);
	struct fsa4480_priv *fsa_priv;

	if (!client)
		return -EINVAL;

	fsa_priv = (struct fsa4480_priv *)i2c_get_clientdata(client);
	if (!fsa_priv)
		return -EINVAL;

	rc = blocking_notifier_chain_register
				(&fsa_priv->fsa4480_notifier, nb);

	dev_dbg(fsa_priv->dev, "%s: registered notifier for %s\n",
		__func__, node->name);
	if (rc)
		return rc;

	/*
	 * as part of the init sequence check if there is a connected
	 * USB C analog adapter
	 */
	if (atomic_read(&(fsa_priv->usbc_mode)) == TYPEC_ACCESSORY_AUDIO) {
		dev_dbg(fsa_priv->dev, "%s: analog adapter already inserted\n",
			__func__);
		rc = fsa4480_usbc_analog_setup_switches(fsa_priv);
	}

	return rc;
}
EXPORT_SYMBOL_GPL(fsa4480_reg_notifier);

/*
 * fsa4480_unreg_notifier - unregister notifier block with fsa driver
 *
 * @nb - notifier block of fsa4480
 * @node - phandle node to fsa4480 device
 *
 * Returns 0 on pass, or error code
 */
int fsa4480_unreg_notifier(struct notifier_block *nb,
			     struct device_node *node)
{
	struct i2c_client *client = of_find_i2c_device_by_node(node);
	struct fsa4480_priv *fsa_priv;

	if (!client)
		return -EINVAL;

	fsa_priv = (struct fsa4480_priv *)i2c_get_clientdata(client);
	if (!fsa_priv)
		return -EINVAL;

	fsa4480_usbc_update_settings(fsa_priv, 0x18, 0x98);
	return blocking_notifier_chain_unregister
					(&fsa_priv->fsa4480_notifier, nb);
}
EXPORT_SYMBOL_GPL(fsa4480_unreg_notifier);

static int fsa4480_validate_display_port_settings(struct fsa4480_priv *fsa_priv)
{
	u32 switch_status = 0;

	regmap_read(fsa_priv->regmap, FSA4480_SWITCH_STATUS1, &switch_status);

	if ((switch_status != 0x23) && (switch_status != 0x1C)) {
		pr_err("AUX SBU1/2 switch status is invalid = %u\n",
				switch_status);
		return -EIO;
	}

	return 0;
}
/*
 * fsa4480_switch_event - configure FSA switch position based on event
 *
 * @node - phandle node to fsa4480 device
 * @event - fsa_function enum
 *
 * Returns int on whether the switch happened or not
 */
int fsa4480_switch_event(struct device_node *node,
			 enum fsa_function event)
{
	int switch_control = 0;
	struct i2c_client *client = of_find_i2c_device_by_node(node);
	struct fsa4480_priv *fsa_priv;

	if (!client)
		return -EINVAL;

	fsa_priv = (struct fsa4480_priv *)i2c_get_clientdata(client);
	if (!fsa_priv)
		return -EINVAL;
	if (!fsa_priv->regmap)
		return -EINVAL;

	switch (event) {
	case FSA_MIC_GND_SWAP:
		regmap_read(fsa_priv->regmap, FSA4480_SWITCH_CONTROL,
				&switch_control);
		if ((switch_control & 0x07) == 0x07)
			switch_control = 0x0;
		else
			switch_control = 0x7;
		fsa4480_usbc_update_settings(fsa_priv, switch_control, 0x9F);
		break;
	case FSA_USBC_ORIENTATION_CC1:
		fsa4480_usbc_update_settings(fsa_priv, 0x18, 0xF8);
		return fsa4480_validate_display_port_settings(fsa_priv);
	case FSA_USBC_ORIENTATION_CC2:
		fsa4480_usbc_update_settings(fsa_priv, 0x78, 0xF8);
		return fsa4480_validate_display_port_settings(fsa_priv);
	case FSA_USBC_DISPLAYPORT_DISCONNECTED:
		fsa4480_usbc_update_settings(fsa_priv, 0x18, 0x98);
		break;
	default:
		break;
	}

	return 0;
}
EXPORT_SYMBOL_GPL(fsa4480_switch_event);

static void fsa4480_usbc_analog_work_fn(struct work_struct *work)
{
	struct fsa4480_priv *fsa_priv =
		container_of(work, struct fsa4480_priv, usbc_analog_work);

	if (!fsa_priv) {
		pr_err("%s: fsa container invalid\n", __func__);
		return;
	}
	fsa4480_usbc_analog_setup_switches(fsa_priv);
	pm_relax(fsa_priv->dev);
}

static void fsa4480_update_reg_defaults(struct regmap *regmap)
{
	u8 i;

	for (i = 0; i < ARRAY_SIZE(fsa_reg_i2c_defaults); i++)
		regmap_write(regmap, fsa_reg_i2c_defaults[i].reg,
				   fsa_reg_i2c_defaults[i].val);
}

static int fsa4480_probe(struct i2c_client *i2c)
{
	struct typec_mux_desc mux_desc = { };
	struct fsa4480_priv *fsa_priv;
	unsigned int reg_value = 0;
	int rc = 0;

	fsa_priv = devm_kzalloc(&i2c->dev, sizeof(*fsa_priv),
				GFP_KERNEL);
	if (!fsa_priv)
		return -ENOMEM;

	fsa_priv->dev = &i2c->dev;

	fsa_priv->regmap = devm_regmap_init_i2c(i2c, &fsa4480_regmap_config);
	if (IS_ERR_OR_NULL(fsa_priv->regmap)) {
		dev_err(fsa_priv->dev, "%s: Failed to initialize regmap: %d\n",
			__func__, rc);
		if (!fsa_priv->regmap) {
			rc = -EINVAL;
			goto err_data;
		}
		rc = PTR_ERR(fsa_priv->regmap);
		goto err_data;
	}

	/* DT switches (same property names as the Oplus driver) */
	if (device_property_read_u32(fsa_priv->dev,
			"fsa4480,use-3rd-usb-protocal", &fsa_priv->usb_protocal))
		fsa_priv->usb_protocal = 1;
	if (device_property_read_u32(fsa_priv->dev,
			"fsa4480,switch-to-fast-charger-support",
			&fsa_priv->switch_to_fast_charger))
		fsa_priv->switch_to_fast_charger = 1;

	fsa4480_update_reg_defaults(fsa_priv->regmap);
	devm_regmap_qti_debugfs_register(fsa_priv->dev, fsa_priv->regmap);

	/* identify the switch chip (same IDs as the Oplus driver) */
	fsa_priv->vendor = FSA4480_VENDOR_FSA4480;
	if (!regmap_read(fsa_priv->regmap, FSA4480_DEVICE_ID, &reg_value)) {
		switch (reg_value) {
		case 0x49:
			fsa_priv->vendor = FSA4480_VENDOR_HL5280;
			break;
		case 0xF1:
			fsa_priv->vendor = FSA4480_VENDOR_DIO4480;
			break;
		case 0x31:
			fsa_priv->vendor = FSA4480_VENDOR_WAS4783;
			break;
		case 0xF5:
			fsa_priv->vendor = FSA4480_VENDOR_DIO4483;
			break;
		default:
			fsa_priv->vendor = FSA4480_VENDOR_FSA4480;
			break;
		}
	}
	dev_info(fsa_priv->dev, "%s: chip id=0x%02x vendor=%u fast_chg_support=%u usb_protocal=%u\n",
		 __func__, reg_value, fsa_priv->vendor,
		 fsa_priv->switch_to_fast_charger, fsa_priv->usb_protocal);

	mux_desc.drvdata = fsa_priv;
	mux_desc.fwnode = dev_fwnode(fsa_priv->dev);
	mux_desc.set = fsa4480_usbc_mux_set;

	fsa_priv->mux = typec_mux_register(fsa_priv->dev, &mux_desc);
	if (IS_ERR(fsa_priv->mux)) {
		rc = dev_err_probe(fsa_priv->dev, PTR_ERR(fsa_priv->mux),
			"failed to register typec mux\n");
		goto err_data;
	}

	mutex_init(&fsa_priv->notification_lock);
	mutex_init(&fsa_priv->noti_lock);
	i2c_set_clientdata(i2c, fsa_priv);

	INIT_WORK(&fsa_priv->usbc_analog_work,
		  fsa4480_usbc_analog_work_fn);

	BLOCKING_INIT_NOTIFIER_HEAD(&fsa_priv->fsa4480_notifier);

	dev_info(fsa_priv->dev, "%s: charge switching handled by wcd_usbss bridge\n",
		 __func__);

	return 0;

err_data:
	return rc;
}

static void fsa4480_remove(struct i2c_client *i2c)
{
	struct fsa4480_priv *fsa_priv =
			(struct fsa4480_priv *)i2c_get_clientdata(i2c);

	if (!fsa_priv)
		return;

	typec_mux_unregister(fsa_priv->mux);
	fsa4480_usbc_update_settings(fsa_priv, 0x18, 0x98);
	cancel_work_sync(&fsa_priv->usbc_analog_work);
	pm_relax(fsa_priv->dev);
	mutex_destroy(&fsa_priv->noti_lock);
	mutex_destroy(&fsa_priv->notification_lock);
	dev_set_drvdata(&i2c->dev, NULL);
}

static const struct of_device_id fsa4480_i2c_dt_match[] = {
	{
		.compatible = "qcom,fsa4480-i2c",
	},
	{}
};

static struct i2c_driver fsa4480_i2c_driver = {
	.driver = {
		.name = FSA4480_I2C_NAME,
		.of_match_table = fsa4480_i2c_dt_match,
		.probe_type = PROBE_PREFER_ASYNCHRONOUS,
	},
	.probe = fsa4480_probe,
	.remove = fsa4480_remove,
};

/*
 * Oplus charge protocol (UFCS / SVOOC / VOOC) DPDM switch bridge.
 *
 * The audio/USB switch on this board is the WCD939x USBSS (wcd_usbss_i2c),
 * not a discrete FSA4480.  oplus_chg_v2 asks the chg_glink notifier chain to
 * move D+/D- from the AP DPDM pins to the dedicated fast-charge pins, and
 * wcd_usbss_i2c drives that switch through its exported
 * wcd_usbss_switch_update(WCD_USBSS_CHARGER, CONNECT/DISCONNECT).
 *
 * wcd_usbss_i2c loads early in the boot batch (before oplus_chg_v2), so it
 * cannot depend on oplus_chg_v2's exported notifier API itself.  This module
 * loads right after oplus_chg_v2 and forwards the chain events to it.
 */
#define OPLUS_CHG_STATE_DPDM		0x0
#define OPLUS_CHG_STATE_FAST_CHG	0x1
#define OPLUS_CHG_STATE_AUDIO		0x2
#define OPLUS_CHG_STATE_SUPPORT		0x10
#define WCD_USBSS_CHARGER_CTYPE		6
#define WCD_USBSS_CABLE_DISCONNECT	0
#define WCD_USBSS_CABLE_CONNECT		1

extern int wcd_usbss_switch_update(int ctype, int connect_status);

struct oplus_chg_bridge {
	struct notifier_block nb;
	atomic_t fast_chg;
};

static struct oplus_chg_bridge chg_bridge;

static int oplus_chg_bridge_event(struct notifier_block *nb,
				  unsigned long event, void *ptr)
{
	struct oplus_chg_bridge *bridge =
		container_of(nb, struct oplus_chg_bridge, nb);
	int ret;

	switch (event) {
	case OPLUS_CHG_STATE_DPDM:
		ret = wcd_usbss_switch_update(WCD_USBSS_CHARGER_CTYPE,
					      WCD_USBSS_CABLE_DISCONNECT);
		if (!ret)
			atomic_set(&bridge->fast_chg, 0);
		pr_info("oplus_chg_bridge: switch to DPDM ret=%d\n", ret);
		break;
	case OPLUS_CHG_STATE_FAST_CHG:
		ret = wcd_usbss_switch_update(WCD_USBSS_CHARGER_CTYPE,
					      WCD_USBSS_CABLE_CONNECT);
		if (!ret)
			atomic_set(&bridge->fast_chg, 1);
		pr_info("oplus_chg_bridge: switch to fast charger ret=%d\n", ret);
		break;
	case OPLUS_CHG_STATE_AUDIO:
		return atomic_read(&bridge->fast_chg) ?
			(OPLUS_CHG_STATE_SUPPORT | OPLUS_CHG_STATE_FAST_CHG) :
			(OPLUS_CHG_STATE_SUPPORT | OPLUS_CHG_STATE_DPDM);
	default:
		break;
	}
	return NOTIFY_OK;
}

static int __init fsa4480_init(void)
{
	bool bridge_ok = false;
	int rc, i;

	atomic_set(&chg_bridge.fast_chg, 0);
	chg_bridge.nb.notifier_call = oplus_chg_bridge_event;
	chg_bridge.nb.priority = 0;
	for (i = 0; i < 30; i++) {
		rc = register_chg_glink_notifier(&chg_bridge.nb);
		if (!rc)
			break;
		usleep_range(1000, 1005);
	}
	if (!rc) {
		bridge_ok = true;
		pr_info("fsa4480: chg_glink bridge to wcd_usbss registered\n");
	} else {
		pr_err("fsa4480: chg_glink bridge register failed: %d\n", rc);
	}

	rc = i2c_add_driver(&fsa4480_i2c_driver);
	if (rc) {
		pr_err("fsa4480: Failed to register I2C driver: %d\n", rc);
		if (bridge_ok)
			unregister_chg_glink_notifier(&chg_bridge.nb);
	}

	return rc;
}
module_init(fsa4480_init);

static void __exit fsa4480_exit(void)
{
	unregister_chg_glink_notifier(&chg_bridge.nb);
	i2c_del_driver(&fsa4480_i2c_driver);
}
module_exit(fsa4480_exit);

MODULE_DESCRIPTION("FSA4480 I2C driver");
MODULE_LICENSE("GPL");
