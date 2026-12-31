// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <stdbool.h>

typedef struct {
    double epoch, motion, eccentricity, inclination, node, perigee, anomaly, drag;
} FloeElements;

typedef struct { double x, y, z; } FloePosition;
double floeSiderealTime(double unixSeconds);
bool floePositionAt(FloeElements elements, double unixSeconds, FloePosition * _Nonnull result);
