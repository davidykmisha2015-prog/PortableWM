#define _POSIX_C_SOURCE 200809L
#include "lock.h"

#include <pwd.h>
#include <security/pam_appl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int pam_conv_cb(int num_msg, const struct pam_message **msg,
                       struct pam_response **resp, void *appdata_ptr) {
    if (num_msg <= 0 || !msg || !resp || !appdata_ptr) {
        return PAM_CONV_ERR;
    }

    struct pam_response *replies = calloc((size_t)num_msg, sizeof(struct pam_response));
    if (!replies) return PAM_BUF_ERR;

    const char *password = (const char *)appdata_ptr;
    for (int i = 0; i < num_msg; i++) {
        switch (msg[i]->msg_style) {
            case PAM_PROMPT_ECHO_OFF:
            case PAM_PROMPT_ECHO_ON:
                replies[i].resp = strdup(password);
                if (!replies[i].resp) {
                    for (int j = 0; j < i; j++) free(replies[j].resp);
                    free(replies);
                    return PAM_BUF_ERR;
                }
                break;
            default:
                break;
        }
    }

    *resp = replies;
    return PAM_SUCCESS;
}

bool pwm_verify_password(const char *password) {
    if (!password) return false;

    struct passwd *pw = getpwuid(getuid());
    if (!pw || !pw->pw_name) return false;

    // pam_unix spawns unix_chkpwd and waits for it; temporarily restore SIGCHLD to SIG_DFL
    struct sigaction dfl, old_sa;
    memset(&dfl, 0, sizeof(dfl));
    dfl.sa_handler = SIG_DFL;
    sigaction(SIGCHLD, &dfl, &old_sa);

    struct pam_conv conv = {
        .conv = pam_conv_cb,
        .appdata_ptr = (void *)password,
    };

    pam_handle_t *pamh = NULL;
    int ret = pam_start("login", pw->pw_name, &conv, &pamh);
    if (ret == PAM_SUCCESS && pamh) {
        ret = pam_authenticate(pamh, 0);
        if (ret == PAM_SUCCESS) {
            ret = pam_acct_mgmt(pamh, 0);
        }
    }
    if (pamh) {
        pam_end(pamh, ret);
    }

    sigaction(SIGCHLD, &old_sa, NULL);
    return ret == PAM_SUCCESS;
}
