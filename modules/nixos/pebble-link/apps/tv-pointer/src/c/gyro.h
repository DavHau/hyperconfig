#pragma once
// The gyroscope calls of our own firmware (PebbleOS branch `pointer`, pebble/applib/accel_service.h). The public SDK
// doesn't know them, so gyro.c jumps to them by their place in the firmware's table. A firmware without them must
// never run this app: the package gives the app the SDK version 5.240, which only ours starts.
#include <stdbool.h>
#include <stdint.h>

typedef struct __attribute__((packed)) { int16_t x, y, z; } GyroRawData;  // 1/32 degree per second
bool gyro_service_enable(bool on);
uint32_t gyro_service_read(uint32_t from, GyroRawData *buffer, uint32_t max_samples, uint32_t *first);
