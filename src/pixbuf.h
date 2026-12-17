/* Pictures through gdk-pixbuf, kept in C so the glib headers stay out of
 * Zig's translation: the formats wstk's decoders do not read, and saving
 * edited pictures. Pixels are RGBA with straight alpha, rows packed,
 * allocated with malloc; free them with free(). */
#ifndef WAYSTEP_IV_PIXBUF_H
#define WAYSTEP_IV_PIXBUF_H

#include <stdint.h>

/* The first frame of any picture gdk-pixbuf reads, as stored (not
 * turned by its orientation). Sets *w and *h. NULL on error. */
uint8_t *iv_pixbuf_load(const char *path, int *w, int *h);

/* gdk-pixbuf's name for the format of the file at path, such as "gif",
 * into buf (NUL-terminated); 0 when it does not know it. */
int iv_pixbuf_format(const char *path, char *buf, int len);

/* Saves w x h RGBA pixels (alpha true) or RGB pixels to path as type
 * ("png", "jpeg", "tiff", "bmp" or "ico"). 1 on success. */
int iv_pixbuf_save(const char *path, const char *type, const uint8_t *data, int w, int h, int alpha);

#endif
