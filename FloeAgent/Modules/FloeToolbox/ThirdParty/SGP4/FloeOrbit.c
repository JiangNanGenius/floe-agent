// SPDX-License-Identifier: MPL-2.0
#include "FloeOrbit.h"
#define dpper floe_dpper
#define dscom floe_dscom
#define dsinit floe_dsinit
#define dspace floe_dspace
#define initl floe_initl
#define sgp4init floe_sgp4init
#define sgp4 floe_sgp4
#define getgravconst floe_getgravconst
#define gstime floe_gstime
#define jday floe_jday
#include "upstream/SGP4.c"

static double julianDate(double seconds) { return 2440587.5 + seconds / 86400.0; }
double floeSiderealTime(double seconds) { return gstime(julianDate(seconds)); }

// GP CSV uses UTC, revolutions/day, degrees and Earth radii. Return TEME in metres.
bool floePositionAt(FloeElements e, double seconds, FloePosition *result) {
    double delta = seconds - e.epoch;
    if (!isfinite(delta) || fabs(delta) > 7 * 86400) return false;
    ElsetRec sat = {0};
    sat.whichconst = wgs72;
    sat.jdsatepoch = julianDate(e.epoch);
    sat.no_kozai = e.motion * twopi / 1440.0;
    sat.ecco = e.eccentricity;
    sat.inclo = e.inclination * deg2rad;
    sat.nodeo = e.node * deg2rad;
    sat.argpo = e.perigee * deg2rad;
    sat.mo = e.anomaly * deg2rad;
    sat.bstar = e.drag;
    double r[3], v[3];
    if (!sgp4init('i', &sat) || sat.error ||
        !sgp4(&sat, delta / 60.0, r, v) || sat.error) return false;
    *result = (FloePosition){1000 * r[0], 1000 * r[1], 1000 * r[2]};
    return isfinite(result->x) && isfinite(result->y) && isfinite(result->z);
}
