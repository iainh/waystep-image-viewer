/* See pixbuf.h. */
#include "pixbuf.h"

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <stdlib.h>
#include <string.h>

uint8_t *iv_pixbuf_load(const char *path, int *w, int *h) {
	GError *err = NULL;
	GdkPixbuf *pb = gdk_pixbuf_new_from_file(path, &err);
	if (err) g_error_free(err);
	if (!pb) return NULL;
	int pw = gdk_pixbuf_get_width(pb), ph = gdk_pixbuf_get_height(pb);
	int n = gdk_pixbuf_get_n_channels(pb), stride = gdk_pixbuf_get_rowstride(pb);
	int alpha = gdk_pixbuf_get_has_alpha(pb);
	const guchar *px = gdk_pixbuf_read_pixels(pb);
	uint8_t *out = malloc((size_t)pw * ph * 4);
	if (out) {
		for (int y = 0; y < ph; y++)
			for (int x = 0; x < pw; x++) {
				const guchar *s = px + (size_t)y * stride + (size_t)x * n;
				uint8_t *d = out + ((size_t)y * pw + x) * 4;
				d[0] = s[0];
				d[1] = s[1];
				d[2] = s[2];
				d[3] = alpha ? s[3] : 255;
			}
		*w = pw;
		*h = ph;
	}
	g_object_unref(pb);
	return out;
}

int iv_pixbuf_format(const char *path, char *buf, int len) {
	GdkPixbufFormat *f = gdk_pixbuf_get_file_info(path, NULL, NULL);
	if (!f || len < 1) return 0;
	gchar *name = gdk_pixbuf_format_get_name(f);
	if (!name) return 0;
	strncpy(buf, name, len - 1);
	buf[len - 1] = 0;
	g_free(name);
	return 1;
}

int iv_pixbuf_save(const char *path, const char *type, const uint8_t *data, int w, int h, int alpha) {
	int n = alpha ? 4 : 3;
	GdkPixbuf *pb = gdk_pixbuf_new_from_data(data, GDK_COLORSPACE_RGB, alpha, 8, w, h, w * n, NULL, NULL);
	if (!pb) return 0;
	GError *err = NULL;
	gboolean ok;
	if (strcmp(type, "jpeg") == 0)
		ok = gdk_pixbuf_save(pb, path, type, &err, "quality", "92", NULL);
	else
		ok = gdk_pixbuf_save(pb, path, type, &err, NULL);
	if (err) g_error_free(err);
	g_object_unref(pb);
	return ok ? 1 : 0;
}
