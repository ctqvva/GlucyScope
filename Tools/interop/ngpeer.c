// JugglucoNG-side ICE peer for GlucyScope interop tests.
// Plays the phone (side 0, controlling/offerer) using JugglucoNG's libjuice and
// its udp_header framing (net/ICE/udp_header.h). Signaling on stdin/stdout:
//   out: LOCAL <sdp>   CAND <line>   DONE   STATE <name>   START_ACKED   GOT_ASK <id>   SENT
//   in:  REMOTE <sdp>  CAND <line>   RDONE
// SDP newlines are encoded as '|'.
#include <juice/juice.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>
#include "udp_header.h"

static juice_agent_t *agent;
static volatile int connected = 0, start_acked = 0, asked = -1, data_acked = 0;

static void out(const char *tag, const char *s) {
    printf("%s", tag);
    if (s) { putchar(' '); for (const char *p = s; *p; p++) putchar(*p == '\n' ? '|' : (*p == '\r' ? ' ' : *p)); }
    putchar('\n'); fflush(stdout);
}
static uint32_t rel(void) { struct timeval tv; gettimeofday(&tv, 0); return (uint32_t)((tv.tv_sec % 3000) * 10000 + tv.tv_usec / 100); }

static void on_state(juice_agent_t *a, juice_state_t s, void *u) {
    out("STATE", juice_state_to_string(s));
    if (s == JUICE_STATE_CONNECTED || s == JUICE_STATE_COMPLETED) connected = 1;
}
static void on_cand(juice_agent_t *a, const char *sdp, void *u) { out("CAND", sdp); }
static void on_done(juice_agent_t *a, void *u) { out("DONE", NULL); }
static void on_recv(juice_agent_t *a, const char *data, size_t size, void *u) {
    if (size < sizeof(udp_header)) return;
    udp_header h; memcpy(&h, data, sizeof h);
    if (h.com == START) {
        if (h.ack) { start_acked = 1; return; }
        h.ack = 1; juice_send(agent, (const char *)&h, sizeof h);        // echo
    } else if (h.com == ASK && !h.ack && h.side == 0) {                     // our sender channel
        asked = h.trans_id; h.ack = 1; juice_send(agent, (const char *)&h, sizeof h);
    } else if (h.com == DATA && h.ack && h.side == 0) {
        data_acked = 1;
    }
}

int main(void) {
    juice_set_log_level(getenv("NGPEER_LOG") ? JUICE_LOG_LEVEL_DEBUG : JUICE_LOG_LEVEL_WARN);
    juice_config_t cfg; memset(&cfg, 0, sizeof cfg);
    cfg.concurrency_mode = JUICE_CONCURRENCY_MODE_THREAD;
    cfg.bind_address = getenv("NGPEER_BIND");   // e.g. 127.0.0.1 (loopback-only test)
    cfg.cb_state_changed = on_state; cfg.cb_candidate = on_cand;
    cfg.cb_gathering_done = on_done; cfg.cb_recv = on_recv;
    agent = juice_create(&cfg);
    char sdp[JUICE_MAX_SDP_STRING_LEN];
    juice_get_local_description(agent, sdp, sizeof sdp);
    out("LOCAL", sdp);
    juice_gather_candidates(agent);
    char line[8192];
    int sent = 0;
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\n")] = 0;
        for (char *p = line; *p; p++) if (*p == '|') *p = '\n';
        if (!strncmp(line, "REMOTE ", 7)) juice_set_remote_description(agent, line + 7);
        else if (!strncmp(line, "CAND ", 5)) juice_add_remote_candidate(agent, line + 5);
        else if (!strcmp(line, "RDONE")) juice_set_remote_gathering_done(agent);
        else if (!strcmp(line, "RUN")) {
            // START handshake (ICE_data::sendStart), side 0, then one DATA message
            for (int i = 0; i < 50 && !connected; i++) usleep(100000);
            for (int i = 0; i < 50 && !start_acked; i++) {
                udp_header h = {0}; h.rel_msec = rel(); h.com = START; h.side = 0; h.trans_id = 0;
                juice_send(agent, (const char *)&h, sizeof h); usleep(100000);
            }
            if (start_acked) out("START_ACKED", NULL);
            for (int i = 0; i < 100 && asked < 0; i++) usleep(100000);
            if (asked >= 0) { char b[32]; snprintf(b, sizeof b, "%d", asked); out("GOT_ASK", b); }
            const char msg[] = "hello-from-jugglucong";
            char pkt[64]; udp_header h = {0}; h.rel_msec = rel(); h.com = DATA; h.side = 0; h.fin = 1; h.trans_id = 0; h.index = 0;
            memcpy(pkt, &h, sizeof h); memcpy(pkt + sizeof h, msg, sizeof msg - 1);
            for (int i = 0; i < 30 && !data_acked; i++) { juice_send(agent, pkt, sizeof h + sizeof msg - 1); usleep(200000); }
            if (data_acked) out("SENT", NULL);
            sent = 1;
        } else if (!strcmp(line, "QUIT")) break;
    }
    (void)sent;
    juice_destroy(agent);
    return 0;
}
