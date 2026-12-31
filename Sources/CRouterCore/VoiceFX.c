// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-31.
// Karaoke voice effects. Mono, sample by sample, no allocation or locks while running.
#include "RouterCore.h"
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define FX_RING 16384  // power of two; > 85 ms at 192 kHz
#define FX_MASK (FX_RING - 1)
#define FX_LINES 8
#define FX_GRAINS 12
#define PD_RING 4096
#define PD_WINDOW 512

typedef struct { float *buf; int len, pos; } FxDelay;

static float fx_delay_tick(FxDelay *d, float x) {
    const float y = d->buf[d->pos];
    d->buf[d->pos] = x;
    if (++d->pos >= d->len) d->pos = 0;
    return y;
}

typedef struct { double b0, b1, b2, a1, a2, z1, z2; } FxBiquad;

static void fx_biquad_design(FxBiquad *q, double rate, double hz, double Q, int highpass) {
    const double w = 2.0 * M_PI * fmin(hz, rate * 0.45) / rate, al = sin(w) / (2.0 * Q), c = cos(w), a0 = 1.0 + al;
    const double k = highpass ? (1.0 + c) / 2.0 : (1.0 - c) / 2.0;
    q->b0 = q->b2 = k / a0;
    q->b1 = (highpass ? -2.0 : 2.0) * k / a0;
    q->a1 = -2.0 * c / a0;
    q->a2 = (1.0 - al) / a0;
}

static inline float fx_biquad_tick(FxBiquad *q, float x) {
    const double y = q->b0 * x + q->z1;
    q->z1 = q->b1 * x - q->a1 * y + q->z2;
    q->z2 = q->b2 * x - q->a2 * y;
    return (float)y;
}

/// Copies the voice at another pitch by overlapping two-period grains (pitch-synchronous overlap-add).
/// `ratio` moves the pitch, `formant` the character of the voice.
typedef struct {
    struct { double pos; float len, k, step, gain; int on; } grain[FX_GRAINS];
    double next, mark;
    float delay;
} FxGrains;

struct ARVoiceFX {
    _Atomic int wantEffect, wantRoot, wantScale;
    _Atomic float wantStrength;
    _Atomic float addedDelay, pitchHz;
    double rate;
    int effect;
    float mix, strength, kMix, kStrength;

    float ring[FX_RING], soft[FX_RING];  // input, and a low-passed copy for finding the pulses of the voice
    int64_t w;
    float lp1, lp2, kSoft;

    // reverb
    FxDelay pre, diff[4], line[FX_LINES];
    float damp[FX_LINES], lineGain[FX_LINES], kDamp;
    FxBiquad wetHP;
    float *mem;
    size_t memFrames;

    // echo, double
    FxDelay echo;
    float echoLP;
    double lfo1, lfo2;

    // radio
    FxBiquad rHP1, rHP2, rLP1, rLP2;

    // pitch detector at rate / decim
    int decim, decimFill, hop, hopFill;
    FxBiquad dLP1, dLP2;
    float pd[PD_RING];
    int64_t pdPos;
    double pdRate;
    double period;      // samples at `rate`, last good value
    int voiced, misses;
    float voicedEnv, kVoiced;
    double lastHz[3];

    // tuning
    int note;           // held target, MIDI
    double corr;        // semitones, smoothed
    double head, oldHead, fade, fadeLen;
    float delayAvg;

    FxGrains g1, g2;
    double h1, h2;      // smoothed harmony ratios (log2)
    uint32_t rng;
};

static const float kLineSeconds[FX_LINES] = { 0.0297f, 0.0337f, 0.0371f, 0.0411f, 0.0437f, 0.0479f, 0.0531f, 0.0593f };
static const float kDiffSeconds[4] = { 0.0047f, 0.0036f, 0.0127f, 0.0093f };

ARVoiceFX *ar_fx_create(double rate) {
    if (!(rate >= 8000.0 && rate <= 192000.0)) return NULL;
    ARVoiceFX *f = calloc(1, sizeof *f);
    f->rate = rate;
    f->kMix = (float)(1.0 / (0.012 * rate));
    f->kStrength = (float)(1.0 - exp(-1.0 / (0.03 * rate)));
    f->kSoft = (float)(1.0 - exp(-2.0 * M_PI * 700.0 / rate));
    f->kVoiced = (float)(1.0 - exp(-1.0 / (0.012 * rate)));
    int lens[2 + 4 + FX_LINES], n = 0, total = 0;
    lens[n++] = (int)(0.04 * rate);
    lens[n++] = (int)(0.17 * rate);
    for (int i = 0; i < 4; i++) lens[n++] = (int)(kDiffSeconds[i] * rate) | 1;
    for (int i = 0; i < FX_LINES; i++) lens[n++] = (int)(kLineSeconds[i] * rate) | 1;
    for (int i = 0; i < n; i++) total += lens[i];
    f->memFrames = (size_t)total;
    f->mem = calloc((size_t)total, sizeof(float));
    float *m = f->mem;
    FxDelay *all[2 + 4 + FX_LINES] = { &f->pre, &f->echo };
    for (int i = 0; i < 4; i++) all[2 + i] = &f->diff[i];
    for (int i = 0; i < FX_LINES; i++) all[6 + i] = &f->line[i];
    for (int i = 0; i < n; i++) { all[i]->buf = m; all[i]->len = lens[i]; m += lens[i]; }
    fx_biquad_design(&f->wetHP, rate, 220.0, 0.7071, 1);
    fx_biquad_design(&f->rHP1, rate, 450.0, 0.7071, 1);
    fx_biquad_design(&f->rHP2, rate, 450.0, 0.7071, 1);
    fx_biquad_design(&f->rLP1, rate, 2900.0, 0.9, 0);
    fx_biquad_design(&f->rLP2, rate, 2900.0, 0.7071, 0);
    f->decim = (int)fmax(1.0, floor(rate / 22000.0));
    f->pdRate = rate / f->decim;
    f->hop = (int)(0.0027 * f->pdRate);
    fx_biquad_design(&f->dLP1, rate, 2500.0, 0.54, 0);
    fx_biquad_design(&f->dLP2, rate, 2500.0, 1.31, 0);
    f->period = rate / 170.0;
    f->rng = 1;
    f->head = 0.0005 * rate;
    return f;
}

void ar_fx_destroy(ARVoiceFX *f) { if (f) { free(f->mem); free(f); } }

void ar_fx_set(ARVoiceFX *f, int effect, float strength, int root, int scale) {
    if (!isfinite(strength)) strength = 0.0f;
    atomic_store(&f->wantStrength, fminf(fmaxf(strength, 0.0f), 1.0f));
    atomic_store(&f->wantRoot, ((root % 12) + 12) % 12);
    atomic_store(&f->wantScale, scale);
    atomic_store(&f->wantEffect, effect < 0 || effect > AR_FX_ROBOT ? AR_FX_NONE : effect);
}

float ar_fx_added_delay(const ARVoiceFX *f) { return atomic_load(&((ARVoiceFX *)f)->addedDelay); }
float ar_fx_pitch(const ARVoiceFX *f) { return atomic_load(&((ARVoiceFX *)f)->pitchHz); }

/// Clean start for the effect chosen next. Bounded work: about 0.7 MB at 192 kHz, 0.2 MB at 48 kHz.
static void fx_reset(ARVoiceFX *f) {
    memset(f->mem, 0, f->memFrames * sizeof(float));
    memset(f->damp, 0, sizeof f->damp);
    f->echoLP = 0.0f;
    f->wetHP.z1 = f->wetHP.z2 = f->rHP1.z1 = f->rHP1.z2 = f->rHP2.z1 = f->rHP2.z2 = 0.0;
    f->rLP1.z1 = f->rLP1.z2 = f->rLP2.z1 = f->rLP2.z2 = 0.0;
    memset(&f->g1, 0, sizeof f->g1);
    memset(&f->g2, 0, sizeof f->g2);
    f->g1.next = f->g2.next = (double)f->w;
    f->g1.mark = f->g2.mark = (double)f->w - f->period;
    f->corr = 0.0; f->note = 0; f->h1 = f->h2 = 0.0;
    f->head = 0.0005 * f->rate; f->fade = 0.0; f->fadeLen = 0.0;
    f->delayAvg = 0.0f;
    const int big = f->effect == AR_FX_BALLAD;
    const double t60 = big ? 2.8 : 1.1;
    for (int i = 0; i < FX_LINES; i++) f->lineGain[i] = (float)pow(10.0, -3.0 * f->line[i].len / f->rate / t60);
    f->kDamp = (float)(1.0 - exp(-2.0 * M_PI * (big ? 4200.0 : 5500.0) / f->rate));
}

// MARK: Reverb — 8-line feedback delay network behind four diffusers

static float fx_reverb(ARVoiceFX *f, float x) {
    x = fx_delay_tick(&f->pre, fx_biquad_tick(&f->wetHP, x));
    for (int i = 0; i < 4; i++) {
        FxDelay *d = &f->diff[i];
        const float y = d->buf[d->pos], v = x + 0.62f * y;
        x = y - 0.62f * v;
        fx_delay_tick(d, v);
    }
    float o[FX_LINES], out = 0.0f;
    for (int i = 0; i < FX_LINES; i++) {
        const float y = f->line[i].buf[f->line[i].pos];
        f->damp[i] += f->kDamp * (y - f->damp[i]);
        out += (i & 1) ? -y : y;
        o[i] = f->damp[i] * f->lineGain[i];
    }
    for (int s = 1; s < FX_LINES; s <<= 1)  // Hadamard: keeps the energy, mixes every line into every other
        for (int i = 0; i < FX_LINES; i++)
            if (!(i & s)) { const float a = o[i], b = o[i | s]; o[i] = a + b; o[i | s] = a - b; }
    for (int i = 0; i < FX_LINES; i++) fx_delay_tick(&f->line[i], x + o[i] * 0.35355339f + 1e-20f);
    return out * 0.35355339f;
}

// MARK: Pitch detector — YIN on the last ~40 ms, every 2.7 ms

static void fx_detect(ARVoiceFX *f) {
    const int lo = (int)(f->pdRate / 1000.0), hi = (int)(f->pdRate / 70.0);
    // Once locked, a short window follows vibrato and slides much sooner; a long one makes the first decision.
    const int win = f->voiced ? (int)fmin(fmax(1.6 * f->period / f->decim, 0.0085 * f->pdRate), PD_WINDOW) : PD_WINDOW;
    const int n = win + hi + 1;
    float x[PD_WINDOW + 512], d[512];
    if (n > (int)(sizeof x / sizeof *x) || hi + 1 >= 512) return;
    for (int i = 0; i < n; i++) x[i] = f->pd[(f->pdPos - n + i) & (PD_RING - 1)];
    // Compare the newest window with copies one lag older.
    const float *now = x + hi + 1;
    float e0 = 0.0f;
    vDSP_svesq(now, 1, &e0, (vDSP_Length)win);
    int found = 0;
    double lag = 0.0;
    if (e0 / (float)win > 1e-6f) {
        float sum = 0.0f, e = e0;
        d[0] = 1.0f;
        for (int t = 1; t <= hi; t++) {
            const float *old = now - t;
            e += old[0] * old[0] - old[win] * old[win];
            float c = 0.0f;
            vDSP_dotpr(now, 1, old, 1, &c, (vDSP_Length)win);
            const float diff = fmaxf(e0 + e - 2.0f * c, 0.0f);
            sum += diff;
            d[t] = sum > 0.0f ? diff * (float)t / sum : 1.0f;
        }
        int best = 0;
        for (int t = lo; t < hi; t++) {
            if (d[t] < 0.15f) { while (t + 1 < hi && d[t + 1] < d[t]) t++; best = t; break; }
        }
        if (!best && f->voiced) {  // hold on through a breathy moment
            int m = lo;
            for (int t = lo; t < hi; t++) if (d[t] < d[m]) m = t;
            if (d[m] < 0.3f) best = m;
        }
        if (best > 1 && best < hi) {
            const float a = d[best - 1], b = d[best], c = d[best + 1], q = a - 2.0f * b + c;
            lag = best + (q > 1e-9f ? 0.5 * (a - c) / q : 0.0);
            found = 1;
        }
    }
    if (!found) {
        if (++f->misses >= 3) f->voiced = 0;
        return;
    }
    // Median of three: one wrong octave never gets through.
    f->lastHz[2] = f->lastHz[1]; f->lastHz[1] = f->lastHz[0]; f->lastHz[0] = f->pdRate / lag;
    if (!f->voiced) f->lastHz[1] = f->lastHz[2] = f->lastHz[0];
    const double a = f->lastHz[0], b = f->lastHz[1], c = f->lastHz[2];
    const double hz = fmax(fmin(a, b), fmin(fmax(a, b), c));
    f->misses = 0;
    f->voiced = 1;
    f->period = f->rate / hz;
    // The low-passed copy keeps little but the fundamental: one clear peak per period to lock onto.
    f->kSoft = (float)(1.0 - exp(-2.0 * M_PI * hz / f->rate));
}

static int fx_in_scale(int note, int root, int scale) {
    static const int major[12] = { 1, 0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1 }, minor[12] = { 1, 0, 1, 1, 0, 1, 0, 1, 1, 0, 1, 0 };
    const int k = (((note - root) % 12) + 12) % 12;
    return scale == AR_FX_MAJOR ? major[k] : scale == AR_FX_MINOR ? minor[k] : 1;
}

/// Closest note of the key, staying on the held one until another is clearly closer.
static int fx_target(ARVoiceFX *f, double note, int root, int scale) {
    int best = (int)lround(note);
    double dist = 1e9;
    for (int k = (int)floor(note) - 2; k <= (int)floor(note) + 3; k++)
        if (fx_in_scale(k, root, scale) && fabs(k - note) < dist) { dist = fabs(k - note); best = k; }
    if (f->note && f->note != best && fx_in_scale(f->note, root, scale) && fabs(f->note - note) < dist + 0.25) best = f->note;
    f->note = best;
    return best;
}

static int fx_steps(int note, int steps, int root, int scale) {
    const int dir = steps < 0 ? -1 : 1;
    for (int left = abs(steps); left > 0;) { note += dir; if (fx_in_scale(note, root, scale)) left--; }
    return note;
}

static inline float fx_read(const float *ring, double pos) {  // 4-point Hermite
    const int64_t i = (int64_t)floor(pos);
    const float t = (float)(pos - (double)i);
    const float a = ring[(i - 1) & FX_MASK], b = ring[i & FX_MASK], c = ring[(i + 1) & FX_MASK], d = ring[(i + 2) & FX_MASK];
    const float c1 = 0.5f * (c - a), c2 = a - 2.5f * b + 2.0f * c - 0.5f * d, c3 = 0.5f * (d - a) + 1.5f * (b - c);
    return ((c3 * t + c2) * t + c1) * t + b;
}

// MARK: Tuning — a read head that runs slightly fast or slow and jumps by exactly one period of the voice

static float fx_tune(ARVoiceFX *f, double ratio) {
    const double low = 0.0005 * f->rate;
    const double T = fmin(f->period, FX_RING / 4);
    f->head += 1.0 - ratio;
    if (f->fade > 0.0) f->oldHead += 1.0 - ratio;
    else {
        double to = -1.0;
        if (f->head < low) to = f->head + T;
        else if (f->head > low + T + 0.0002 * f->rate) to = f->head - T;
        if (to >= 2.0) {
            f->oldHead = f->head;
            f->head = to;
            f->fadeLen = f->fade = fmin(0.5 * T, 0.003 * f->rate);
        }
    }
    if (f->head < 2.0) f->head = 2.0;
    if (f->oldHead < 2.0) f->oldHead = 2.0;
    float y = fx_read(f->ring, (double)f->w - f->head);
    if (f->fade > 0.0) {
        const float g = (float)(f->fade / f->fadeLen);
        y = y * (1.0f - g) + g * fx_read(f->ring, (double)f->w - f->oldHead);
        f->fade -= 1.0;
    }
    f->delayAvg += 0.0001f * ((float)f->head - f->delayAvg);
    return y;
}

static inline float fx_random(ARVoiceFX *f) {
    f->rng = f->rng * 1664525u + 1013904223u;
    return (float)(f->rng >> 8) / 8388608.0f - 1.0f;
}

static float fx_grains(ARVoiceFX *f, FxGrains *g, double spacing, double formant) {
    const double now = (double)f->w;
    if (now >= g->next) {
        const double T = fmin(f->voiced ? f->period : 0.006 * f->rate, 0.016 * f->rate);
        // Latest place whose whole grain has arrived by the time it is read.
        const double latest = now + T * fmin(1.0, 2.0 / formant - 1.0) - 4.0;
        const double room = latest - 0.2 * T;  // space to move onto the pulse
        if (g->mark < room - 6.0 * T || g->mark > latest + T) g->mark = room - T;
        while (g->mark + T <= room) g->mark += T;
        if (f->voiced) {
            // Center grains on the pulses of the voice, or the overlap sounds hollow.
            const int r = (int)(0.18 * T);
            int at = 0;
            float top = -1e9f;
            for (int k = -r; k <= r; k++) {
                const int64_t p = (int64_t)g->mark + k;
                if (p > f->w) break;
                const float v = f->soft[p & FX_MASK];
                if (v > top) { top = v; at = k; }
            }
            g->mark = fmin(g->mark + 0.25 * at, latest);
        }
        for (int i = 0; i < FX_GRAINS; i++) {
            if (g->grain[i].on) continue;
            const double jitter = f->voiced ? 0.0 : -fabsf(fx_random(f)) * T;
            g->grain[i].on = 1;
            g->grain[i].pos = g->mark + jitter - T;
            g->grain[i].len = (float)(2.0 * T / formant);
            g->grain[i].k = 0.0f;
            g->grain[i].step = (float)formant;
            const double overlap = T / formant / spacing;
            g->grain[i].gain = (float)(1.0 / sqrt(fmax(overlap, 0.35)));
            g->delay += 0.05f * ((float)(now + T / formant - g->mark) - g->delay);
            break;
        }
        g->next = fmax(g->next + spacing, now);
    }
    float y = 0.0f;
    for (int i = 0; i < FX_GRAINS; i++) {
        if (!g->grain[i].on) continue;
        const float p = g->grain[i].k / g->grain[i].len;
        if (p >= 1.0f) { g->grain[i].on = 0; continue; }
        y += g->grain[i].gain * (0.5f - 0.5f * cosf(2.0f * (float)M_PI * p)) * fx_read(f->ring, g->grain[i].pos);
        g->grain[i].pos += g->grain[i].step;
        g->grain[i].k += 1.0f;
    }
    return y;
}

void ar_fx_process(ARVoiceFX *f, float *x, int frames) {
    const int want = atomic_load_explicit(&f->wantEffect, memory_order_relaxed);
    const int root = atomic_load_explicit(&f->wantRoot, memory_order_relaxed), scale = atomic_load_explicit(&f->wantScale, memory_order_relaxed);
    const float strength = atomic_load_explicit(&f->wantStrength, memory_order_relaxed);
    if (want == AR_FX_NONE && f->effect == AR_FX_NONE) { atomic_store_explicit(&f->addedDelay, 0.0f, memory_order_relaxed); return; }
    float added = 0.0f;
    for (int n = 0; n < frames; n++) {
        const float in = isfinite(x[n]) ? x[n] : 0.0f;
        // Changing the effect: fade to the plain voice, start clean, fade in.
        if (want != f->effect) {
            f->mix -= f->kMix;
            if (f->mix <= 0.0f) { f->mix = 0.0f; f->effect = want; f->strength = strength; fx_reset(f); }
        } else if (f->mix < 1.0f) f->mix = fminf(1.0f, f->mix + f->kMix);
        f->strength += f->kStrength * (strength - f->strength);
        const float s = f->strength;

        f->ring[f->w & FX_MASK] = in;
        f->lp1 += f->kSoft * (in - f->lp1);
        f->lp2 += f->kSoft * (f->lp1 - f->lp2);
        f->soft[f->w & FX_MASK] = f->lp2;

        double note = 0.0;
        if (f->effect >= AR_FX_GENTLE) {
            const float d = fx_biquad_tick(&f->dLP2, fx_biquad_tick(&f->dLP1, in));
            if (++f->decimFill >= f->decim) {
                f->decimFill = 0;
                f->pd[f->pdPos++ & (PD_RING - 1)] = d;
                if (++f->hopFill >= f->hop) { f->hopFill = 0; fx_detect(f); }
            }
            f->voicedEnv += f->kVoiced * ((f->voiced ? 1.0f : 0.0f) - f->voicedEnv);
            if (f->effect <= AR_FX_HARMONY) note = 69.0 + 12.0 * log2(f->rate / f->period / 440.0);
        }

        float y = in;
        switch (f->effect) {
        case AR_FX_STUDIO: y = in + 0.55f * s * fx_reverb(f, in); break;
        case AR_FX_BALLAD: y = in + 0.8f * s * fx_reverb(f, in); break;
        case AR_FX_ECHO: {
            const float e = f->echo.buf[f->echo.pos];
            f->echoLP += 0.35f * (e - f->echoLP);
            fx_delay_tick(&f->echo, in + 0.22f * f->echoLP);
            y = in + 0.75f * s * f->echoLP;
            break;
        }
        case AR_FX_DOUBLE: {
            f->lfo1 += 0.53 / f->rate; if (f->lfo1 >= 1.0) f->lfo1 -= 1.0;
            f->lfo2 += 0.71 / f->rate; if (f->lfo2 >= 1.0) f->lfo2 -= 1.0;
            const double a = (0.019 + 0.0016 * sin(2.0 * M_PI * f->lfo1)) * f->rate, b = (0.029 + 0.0014 * sin(2.0 * M_PI * f->lfo2)) * f->rate;
            y = in + s * (0.62f * fx_read(f->ring, (double)f->w - a) + 0.45f * fx_read(f->ring, (double)f->w - b));
            break;
        }
        case AR_FX_RADIO: {
            const float drive = 2.0f + 10.0f * s;
            float r = fx_biquad_tick(&f->rHP2, fx_biquad_tick(&f->rHP1, in));
            r = tanhf(drive * r) / sqrtf(drive) * 0.75f;
            r = fx_biquad_tick(&f->rLP2, fx_biquad_tick(&f->rLP1, r));
            const float wet = fminf(1.0f, 0.4f + s);
            y = in * (1.0f - wet) + wet * r;
            break;
        }
        case AR_FX_GENTLE: case AR_FX_POPSTAR: {
            const int hard = f->effect == AR_FX_POPSTAR;
            double go = 0.0;
            if (f->voiced) go = (fx_target(f, note, root, scale) - note) * (hard ? 0.5 + 0.5 * s : s);
            else f->note = 0;
            const double tau = hard ? 0.012 * (1.0 - s) + 0.0005 : 0.12 - 0.08 * s;
            f->corr += (1.0 - exp(-1.0 / (tau * f->rate))) * (go - f->corr);
            const float t = fx_tune(f, exp2(f->corr / 12.0));
            added = f->delayAvg;
            y = t + 0.14f * fx_reverb(f, t);
            break;
        }
        case AR_FX_HARMONY: {
            if (f->voiced) {
                const int at = fx_target(f, note, root, scale), free = scale != AR_FX_MAJOR && scale != AR_FX_MINOR;
                // Third above and fourth below within the key; without a key, a fifth and a fourth fit most chords.
                const int up = free ? at + 7 : fx_steps(at, 2, root, scale), down = free ? at - 5 : fx_steps(at, -3, root, scale);
                const double k = 1.0 - exp(-1.0 / (0.012 * f->rate));
                const double a = (up - note) / 12.0, b = (down - note) / 12.0;
                f->h1 = f->voicedEnv < 0.05f ? a : f->h1 + k * (a - f->h1);
                f->h2 = f->voicedEnv < 0.05f ? b : f->h2 + k * (b - f->h2);
            } else f->note = 0;
            const double T = f->voiced ? f->period : 0.006 * f->rate;
            const float h = 0.75f * f->voicedEnv * (fx_grains(f, &f->g1, T / exp2(f->h1), 1.04) + fx_grains(f, &f->g2, T / exp2(f->h2), 0.96));
            y = in + s * h + 0.14f * fx_reverb(f, in + s * h);
            break;
        }
        case AR_FX_CHIPMUNK: {
            const double r = exp2((4.0 + 8.0 * s) / 12.0), T = f->voiced ? f->period : 0.006 * f->rate;
            y = fx_grains(f, &f->g1, T / (f->voiced ? r : 1.0), r);
            added = f->g1.delay;
            break;
        }
        case AR_FX_ROBOT: {
            // One fixed note, the key's root near 110 Hz: speech keeps its vowels and loses its melody.
            const double hz = 440.0 * exp2((41 + (root + 7) % 12 - 69) / 12.0);
            const float r = fx_grains(f, &f->g1, f->rate / hz, 1.0);
            y = in * (1.0f - fminf(1.0f, 0.3f + s)) + fminf(1.0f, 0.3f + s) * r;
            added = f->g1.delay;
            break;
        }
        default: break;
        }
        x[n] = in + f->mix * (y - in);
        f->w++;
    }
    atomic_store_explicit(&f->addedDelay, (float)fmax(added / f->rate, 0.0), memory_order_relaxed);
    atomic_store_explicit(&f->pitchHz, f->voiced && f->effect >= AR_FX_GENTLE ? (float)(f->rate / f->period) : 0.0f, memory_order_relaxed);
}
