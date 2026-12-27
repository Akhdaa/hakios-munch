/* Adapted from xiongnemo/hakios-alioth 89ed784 (MIT). */
#ifndef DARWIN_BOARD_APPGL_H
#define DARWIN_BOARD_APPGL_H

#include <stdint.h>
#include "board/gl.h"

struct darwin_gl *darwin_gl_create_shared(int version, struct darwin_gl *share);
int darwin_gl_is_current(const struct darwin_gl *gl);
int darwin_gl_has_current(void);
int darwin_gl_copy(struct darwin_gl *gl, unsigned renderbuffer, unsigned texture, int flip);

void darwin_gl_frame_done(void);
#endif
