/* Pictures through gdk-pixbuf, kept in C so the glib headers stay out of
 * Zig's translation: the formats wstk's decoders do not read, and saving
 * edited pictures. Pixels are RGBA with straight alpha, rows packed,
 * allocated with malloc; free them with free(). */
#ifndef WAYSTEP_IV_PIXBUF_H
#define WAYSTEP_IV_PIXBUF_H

#include <stddef.h>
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

/* An animated picture (GIF, animated WebP or PNG where a loader reads
 * them), played as gdk-pixbuf composites it: NULL for a still one. */
struct iv_anim;
struct iv_anim *iv_anim_open(const char *path, int *w, int *h);
/* Copies the current frame into out, w x h RGBA. 1 on success. */
int iv_anim_frame(struct iv_anim *a, uint8_t *out, int w, int h);
/* How long the current frame shows, in milliseconds; -1 for ever. */
int iv_anim_delay(struct iv_anim *a);
/* Moves the clock on by ms; 1 when the frame changed. */
int iv_anim_advance(struct iv_anim *a, int ms);
void iv_anim_close(struct iv_anim *a);

/* w x h pixels as a PNG file in memory, malloc'd; sets *len. */
uint8_t *iv_pixbuf_png(const uint8_t *data, int w, int h, int alpha, size_t *len);

#endif
