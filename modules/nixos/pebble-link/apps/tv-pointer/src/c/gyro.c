#include "gyro.h"

// As the SDK's libpebble.a does it for every call; ../../../buildPebbleApp.nix makes its jump_to_pbl_function visible
#define PBL_CALL(name, offset)                                                                     \
  __asm__(".syntax unified\n.thumb\n.global " #name "\n.type " #name ", %function\n.thumb_func\n"  \
          #name ":\n  push {r0, r1, r2, r3}\n  movw r1, #" #offset "\n  b.w jump_to_pbl_function\n")

PBL_CALL(gyro_service_enable, 2780);
PBL_CALL(gyro_service_read, 2784);
