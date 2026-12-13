/* SPDX-License-Identifier: APSL-2.0 */
#ifndef MUNCH_ALT_DSD_H
#define MUNCH_ALT_DSD_H

#include "coachz_bb_qmux.h"
#include "coachz_bb_data.h"

#define MUNCH_DSD_SERVICE          0x2au
#define MUNCH_DSD_GET_STATUS       0x24u
#define MUNCH_DSD_REGISTER_STATUS  0x25u
#define MUNCH_DSD_STATUS_IND        0x26u
#define MUNCH_DSD_BIND_SUBSCRIPTION 0x27u
#define MUNCH_DSD_AVAILABLE_SYSTEMS 0x10u
#define MUNCH_DSD_REGISTER_IND      0x11u
#define MUNCH_DSD_RAT_LTE           3u

enum munch_dsd_status_kind {
    MUNCH_DSD_INVALID, MUNCH_DSD_ABSENT, MUNCH_DSD_NULL, MUNCH_DSD_REPORTED
};

/* CommCenter takes the first DSD system as current. Leave lists with any
 * reported RAT alone, including a null current entry with real alternatives. */
static inline enum munch_dsd_status_kind munch_dsd_status(const uint8_t *sdu, uint32_t n)
{
    if (!cbd_sdu_ok(sdu, n) || CBQ_SDU_HDR + cbd_rd16(sdu + 5) != n)
        return MUNCH_DSD_INVALID;
    const uint32_t msg = cbd_rd16(sdu + 3);
    if (!((sdu[0] == CBQ_QMI_RESPONSE && msg == MUNCH_DSD_GET_STATUS && cbd_error(sdu, n) == 0) ||
          (sdu[0] == CBQ_QMI_INDICATION && msg == MUNCH_DSD_STATUS_IND)))
        return MUNCH_DSD_INVALID;

    uint32_t len = 0;
    const uint8_t *systems = cbd_find(sdu, n, MUNCH_DSD_AVAILABLE_SYSTEMS, &len);
    if (!systems) return MUNCH_DSD_ABSENT;
    if (!len || len != 1u + 16u * systems[0]) return MUNCH_DSD_INVALID;
    for (uint32_t i = 0; i < systems[0]; i++)
        if (cbd_rd32(systems + 1u + 16u * i + 4u) != 0) return MUNCH_DSD_REPORTED;
    return MUNCH_DSD_NULL;
}

/* Count plus one {3GPP, RAT, SO mask} entry. No duplex or LTE CA flags are
 * inferred from NAS registration. An explicit null entry clears the bearer. */
static inline uint32_t munch_dsd_system_tlv(uint8_t *out, uint32_t room, int lte)
{
    const uint8_t system[17] = {1, 0, 0, 0, 0, (uint8_t)(lte ? MUNCH_DSD_RAT_LTE : 0)};
    return cbd_tlv(out, room, MUNCH_DSD_AVAILABLE_SYSTEMS, system, sizeof system);
}

/* Replace an absent or null Available Systems TLV in a validated QMUX copy. */
static inline uint32_t munch_dsd_set_system(uint8_t *frame, uint32_t len, uint32_t room, int lte)
{
    uint8_t *sdu = frame + CBQ_HDR;
    uint32_t prev = 0;
    const uint8_t *system = cbd_find(sdu, len - CBQ_HDR, MUNCH_DSD_AVAILABLE_SYSTEMS, &prev);
    const uint32_t at = system ? (uint32_t)(system - frame) - 3u : len;
    prev = system ? prev + 3u : 0u;
    const uint32_t next = len - prev + 20u;
    if (next > room || next - 1u > 0xffffu) return 0;
    __builtin_memmove(frame + at + 20u, frame + at + prev, len - at - prev);
    munch_dsd_system_tlv(frame + at, room - at, lte);
    cbd_wr16(sdu + 5, next - CBQ_HDR - CBQ_SDU_HDR);
    cbd_wr16(frame + 1, next - 1u);
    return next;
}

/* NAS Get System Info / System Info Indication. Partial indications without
 * LTE evidence keep the last state. A full reply must establish PS service. */
static inline int munch_nas_lte_ps(const uint8_t *sdu, uint32_t n)
{
    if (!cbd_sdu_ok(sdu, n)) return -1;
    const uint32_t msg = cbd_rd16(sdu + 3);
    const int reply = sdu[0] == CBQ_QMI_RESPONSE && msg == 0x4du && cbd_error(sdu, n) == 0;
    if (!reply && !(sdu[0] == CBQ_QMI_INDICATION && msg == 0x4eu)) return -1;

    uint32_t status_len = 0, info_len = 0;
    const uint8_t *status = cbd_find(sdu, n, 0x14u, &status_len);
    const uint8_t *info = cbd_find(sdu, n, 0x19u, &info_len);
    if ((status && status_len != 3) || (info && info_len < 8)) return -1;
    if (status && status[0] != 2u) return 0;  /* Full LTE service. */
    if (info && ((info[0] && info[1] != 2u && info[1] != 3u) ||
                 (info[2] && info[3] != 2u && info[3] != 3u) || (info[6] && info[7])))
        return 0;  /* Non-PS domain/capability or forbidden system. */
    if (status && info && info[0]) return 1;
    return reply ? 0 : -1;
}

#endif
