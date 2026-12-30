// SPDX-License-Identifier: MIT
/*
 * lkf-mic-fadein: a one-channel LADSPA plugin for the X1 Fold "Built-in Microphone"
 * filter-chain. The Lakefield DMIC path starts every capture with a DC offset that
 * decays over ~150 ms (the DSP's DC filter settling); with +30 dB of gain that is an
 * audible thump. On every activation (each time the filter-chain starts streaming) the
 * plugin outputs silence for "Mute (s)", then fades in linearly over "Fade (s)".
 *
 * Self-contained: declares the small part of the LADSPA 1.1 ABI it uses.
 * Build: cc -O2 -shared -fPIC -o lkf-mic-fadein.so lkf-mic-fadein.c
 */
#include <stdlib.h>

typedef float LADSPA_Data;
typedef void *LADSPA_Handle;
typedef int LADSPA_Properties;
typedef int LADSPA_PortDescriptor;
typedef int LADSPA_PortRangeHintDescriptor;

#define LADSPA_PROPERTY_HARD_RT_CAPABLE 0x4
#define LADSPA_PORT_INPUT 0x1
#define LADSPA_PORT_OUTPUT 0x2
#define LADSPA_PORT_CONTROL 0x4
#define LADSPA_PORT_AUDIO 0x8
#define LADSPA_HINT_BOUNDED_BELOW 0x1
#define LADSPA_HINT_BOUNDED_ABOVE 0x2
#define LADSPA_HINT_DEFAULT_LOW 0x80 /* not used */

typedef struct {
	LADSPA_PortRangeHintDescriptor HintDescriptor;
	LADSPA_Data LowerBound;
	LADSPA_Data UpperBound;
} LADSPA_PortRangeHint;

typedef struct _LADSPA_Descriptor {
	unsigned long UniqueID;
	const char *Label;
	LADSPA_Properties Properties;
	const char *Name;
	const char *Maker;
	const char *Copyright;
	unsigned long PortCount;
	const LADSPA_PortDescriptor *PortDescriptors;
	const char *const *PortNames;
	const LADSPA_PortRangeHint *PortRangeHints;
	void *ImplementationData;
	LADSPA_Handle (*instantiate)(const struct _LADSPA_Descriptor *, unsigned long);
	void (*connect_port)(LADSPA_Handle, unsigned long, LADSPA_Data *);
	void (*activate)(LADSPA_Handle);
	void (*run)(LADSPA_Handle, unsigned long);
	void (*run_adding)(LADSPA_Handle, unsigned long);
	void (*set_run_adding_gain)(LADSPA_Handle, LADSPA_Data);
	void (*deactivate)(LADSPA_Handle);
	void (*cleanup)(LADSPA_Handle);
} LADSPA_Descriptor;

enum { P_IN, P_OUT, P_MUTE, P_FADE, P_COUNT };

struct fadein {
	unsigned long rate;
	unsigned long pos; /* samples since activation */
	LADSPA_Data *port[P_COUNT];
};

static LADSPA_Handle instantiate(const LADSPA_Descriptor *d, unsigned long rate)
{
	struct fadein *f = calloc(1, sizeof(*f));

	if (f)
		f->rate = rate;
	return f;
}

static void connect_port(LADSPA_Handle h, unsigned long port, LADSPA_Data *data)
{
	if (port < P_COUNT)
		((struct fadein *)h)->port[port] = data;
}

static void activate(LADSPA_Handle h)
{
	((struct fadein *)h)->pos = 0;
}

static void run(LADSPA_Handle h, unsigned long n)
{
	struct fadein *f = h;
	const LADSPA_Data *in = f->port[P_IN];
	LADSPA_Data *out = f->port[P_OUT];
	unsigned long mute = f->port[P_MUTE] ? (unsigned long)(*f->port[P_MUTE] * f->rate) : 0;
	unsigned long fade = f->port[P_FADE] ? (unsigned long)(*f->port[P_FADE] * f->rate) : 0;
	unsigned long i;

	for (i = 0; i < n; i++, f->pos++) {
		float g;

		if (f->pos < mute)
			g = 0.0f;
		else if (f->pos < mute + fade)
			g = (float)(f->pos - mute) / (float)fade;
		else
			g = 1.0f;
		out[i] = in[i] * g;
	}
	/* Saturate so a long-running stream never wraps back into the mute window. */
	if (f->pos > mute + fade)
		f->pos = mute + fade;
}

static void cleanup(LADSPA_Handle h)
{
	free(h);
}

static const LADSPA_PortDescriptor port_desc[P_COUNT] = {
	LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
	LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
	LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
	LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
};
static const char *const port_names[P_COUNT] = { "In", "Out", "Mute (s)", "Fade (s)" };
static const LADSPA_PortRangeHint port_hints[P_COUNT] = {
	{ 0, 0, 0 },
	{ 0, 0, 0 },
	{ LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE, 0.0f, 2.0f },
	{ LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE, 0.0f, 2.0f },
};

static const LADSPA_Descriptor descriptor = {
	.UniqueID = 0x4c4b4631, /* "LKF1"; local, unregistered */
	.Label = "lkf_mic_fadein",
	.Properties = LADSPA_PROPERTY_HARD_RT_CAPABLE,
	.Name = "LKF mic start-up mute + fade-in",
	.Maker = "x1fold project",
	.Copyright = "MIT",
	.PortCount = P_COUNT,
	.PortDescriptors = port_desc,
	.PortNames = port_names,
	.PortRangeHints = port_hints,
	.instantiate = instantiate,
	.connect_port = connect_port,
	.activate = activate,
	.run = run,
	.cleanup = cleanup,
};

const LADSPA_Descriptor *ladspa_descriptor(unsigned long index)
{
	return index == 0 ? &descriptor : NULL;
}
