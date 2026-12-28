#ifndef PORTABLEWM_LOCK_H
#define PORTABLEWM_LOCK_H

#include <stdbool.h>

// Verify the current user's password via PAM ("login" service).
bool pwm_verify_password(const char *password);

#endif
