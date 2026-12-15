# How Pulsr calculates its scores

All formulas live in [`Shared/ScoreEngine.swift`](../Shared/ScoreEngine.swift). They are transparent, simple and tunable — improvements backed by research are very welcome.

## Inputs (from Apple Health)

| Metric | HealthKit type | Used for |
|---|---|---|
| Heart rate, per-minute average | `heartRate` | Strain, zones, stress |
| HRV (RMSSD) during sleep, from Apple Watch beat-to-beat data | `HKSeriesType.heartbeat()` | Recovery |
| Resting heart rate | `restingHeartRate` | Recovery, strain, body age |
| Respiratory rate during sleep | `respiratoryRate` | Recovery, health monitor |
| Sleep stages | `sleepAnalysis` | Sleep, recovery |
| Wrist temperature, SpO₂ | `appleSleepingWristTemperature`, `oxygenSaturation` | Health monitor |
| VO₂ max, steps, active energy, workouts | various | Body age, strain detail |

A night belongs to the day you woke up (sleep samples starting between 15:00 the previous day and 15:00). If several sources recorded the same night, the one with the most staged sleep wins. Nights under 2 h are treated as naps and ignored.

## Baselines

For each day, the previous 30 days form the baseline. The center is the median and, from 5 nights on, the spread is
1.4826 × MAD (median absolute deviation), so one sick or late night barely moves it. While there are few nights, the baseline is shrunk toward a population prior with a weight of 4 nights:

- ln(HRV, RMSSD): mean ln 40 ms, SD 0.35
- RHR: 60 ± 5 bpm
- Respiratory rate: 15 ± 1 /min

Scores are marked *calibrating* until 7 nights of HRV exist.

## HRV (RMSSD)

Each time the Apple Watch takes an HRV reading it also saves the beat-to-beat timings. Pulsr reads those
series and computes RMSSD per the 1996 ESC/NASPE Task Force definition:

```
RR_i   = t_i − t_(i−1)                      in ms
RMSSD  = √( mean( (RR_i − RR_(i−1))² ) )
```

Artifact handling: an interval right after a recording gap is dropped, intervals outside 300–2000 ms are
dropped, and a successive pair is skipped when the interval changes by more than 20%. A series needs at
least 20 clean pairs. The night's HRV is the geometric mean of every series recorded inside the sleep
window. Apple's SDNN value is no longer used, so the two methods never share a baseline.

## Recovery (0–100 %)

```
z_hrv  = (ln HRV − mean) / SD                       clamp ±3
z_rhr  = −(RHR − mean) / SD                         clamp ±3
z_resp = −|resp − mean| / SD                        clamp 0…3
z_sleep = (sleepPerformance − 0.85) / 0.12          clamp −3…2

composite = (0.55·z_hrv + 0.25·z_rhr + 0.05·z_resp + 0.15·z_sleep) / (sum of available weights)
recovery  = 100 / (1 + e^−(1.25·composite + 0.35))
```

An average night lands around 59 %. Zones: green ≥ 67, yellow 34–66, red < 34.

**Partial recovery.** Nights without HRV (no Apple Watch in bed) still get a score when resting HR and
sleep are both present. The composite uses the remaining weights (RHR 0.25, respiratory 0.05, sleep 0.15),
divided by their sum as above, then multiplied by 0.8 before the logistic so a no-HRV night swings less.
The score is flagged `partial`. With neither HRV nor RHR plus sleep, recovery stays empty ("waiting for
last night's sleep"). Calibration follows whichever baseline drove the score: HRV nights for full, RHR
nights for partial.

**Source preference.** Resting HR uses Garmin's value for the day when one exists. On days with only
another source (Apple Watch), that value is shifted by the median Garmin-minus-other gap learned from days
where both wrote one (needs 3 such days; 0 until then), so the baseline stays on Garmin's scale. When several sources
recorded the same night of sleep, Garmin wins, then staged data, then the most time asleep. HRV comes
from the Apple Watch only and is averaged within that chosen sleep window.

## Strain (0–21)

Per minute of heart rate (gaps ≤ 10 min are linearly interpolated, because the watch samples every few minutes outside workouts):

```
HRR  = (HR − RHR) / (HRmax − RHR)            only minutes with HRR ≥ 0.25 count
TRIMP += HRR · a · e^(b·HRR)                 a, b = 0.64, 1.92 (male) · 0.86, 1.67 (female)   — Banister 1991
strain = 21 · (1 − e^(−TRIMP / 125))
```

HRmax = 208 − 0.7 · age (Tanaka 2001) unless set manually. Zones are 50/60/70/80/90 % of HRmax.

Strain target by recovery: green 14–18, yellow 10–14, red 4–10.

## Sleep

```
need = goal (default 7 h 30)
     + 0.06 h × (yesterday's strain − 10)              if strain > 10
     + 0.25 × Σ last 3 nights' shortfall vs. goal      capped at 1.5 h

hoursVsNeeded = min(1, asleep / need)
efficiency    = asleep / time between first and last sleep sample
consistency   = 1 − mean(|bedtime Δ|, |wake Δ| vs. previous 4 nights) / 120 min
performance   = 100 · (0.6·hoursVsNeeded + 0.2·consistency + 0.2·efficiency)
```

Recommended bedtime = average wake time of the last 7 days − need / 0.92.

## Stress (0–3)

Outside workouts, every heart-rate sample becomes `3 · clamp((HR − RHR − 5) / (0.35 · (HRmax − RHR)), 0, 1)`; during sleep it is scaled down. Values are averaged into 15-minute buckets. Low < 1, medium 1–2, high ≥ 2.

## Body Age

Starts at your age and adds years for each factor (each clamped):

| Factor | Years |
|---|---|
| VO₂ max vs. age/sex norm | −0.45 per ml/kg/min above norm |
| Resting HR | +0.15 per bpm above 62 |
| HRV vs. age norm | −0.06 per ms above norm |
| Sleep duration | +1.2 per hour under 7 h, −0.5 otherwise |
| Sleep consistency | +4 × (0.8 − consistency) |
| Daily steps | −0.25 per 1 000 above 7 000 |
| Zone 2–3 minutes / week | −0.4 per hour above 150 min |

Total is capped at ±12 years. This is a motivational estimate, not a clinical biomarker.

## Journal impact

For each behavior: mean next-day recovery after "yes" days vs. "no" days, as a percentage change. Needs at least 3 of each.
