// Part of Diet Image. Original implementation.
//
// dietimage-jpegcheck — verifies that two JPEG files carry bit-identical
// image data at the DCT level: same dimensions, color space, component
// sampling, quantization tables and every quantized coefficient. This is the
// lossless contract for entropy-only rewrites (Huffman optimization,
// baseline <-> progressive), independent of any decoder's IDCT or upsampling.
//
//   dietimage-jpegcheck --version
//   dietimage-jpegcheck compare <a.jpg> <b.jpg>
//
// Exit codes: 0 identical, 1 different, 2 usage, 3 unreadable/corrupt input.

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "jpeglib.h"

typedef struct {
  struct jpeg_error_mgr base;
  jmp_buf escape;
} ErrorManager;

static void on_error(j_common_ptr info) {
  ErrorManager *manager = (ErrorManager *)info->err;
  longjmp(manager->escape, 1);
}

static void on_message(j_common_ptr info) { (void)info; }

typedef struct {
  struct jpeg_decompress_struct info;
  ErrorManager error;
  FILE *file;
  jvirt_barray_ptr *coefficients;
  int open;
} Reader;

static int open_reader(Reader *reader, const char *path) {
  memset(reader, 0, sizeof *reader);
  reader->file = fopen(path, "rb");
  if (!reader->file) return 0;
  reader->info.err = jpeg_std_error(&reader->error.base);
  reader->error.base.error_exit = on_error;
  reader->error.base.output_message = on_message;
  if (setjmp(reader->error.escape)) return 0;
  jpeg_create_decompress(&reader->info);
  reader->open = 1;
  jpeg_stdio_src(&reader->info, reader->file);
  jpeg_read_header(&reader->info, TRUE);
  reader->coefficients = jpeg_read_coefficients(&reader->info);
  return reader->coefficients != NULL;
}

static void close_reader(Reader *reader) {
  if (reader->open) jpeg_destroy_decompress(&reader->info);
  if (reader->file) fclose(reader->file);
}

static int quant_equal(const JQUANT_TBL *a, const JQUANT_TBL *b) {
  if (!a || !b) return a == b;
  return memcmp(a->quantval, b->quantval, sizeof a->quantval) == 0;
}

// Returns 0 identical, 1 different. Must be called inside the setjmp scope.
static int compare(Reader *a, Reader *b, char *reason, size_t reason_size) {
  struct jpeg_decompress_struct *x = &a->info, *y = &b->info;
  if (x->image_width != y->image_width || x->image_height != y->image_height) {
    snprintf(reason, reason_size, "dimensions differ");
    return 1;
  }
  if (x->num_components != y->num_components || x->jpeg_color_space != y->jpeg_color_space ||
      x->data_precision != y->data_precision) {
    snprintf(reason, reason_size, "color space or precision differ");
    return 1;
  }
  for (int c = 0; c < x->num_components; c++) {
    jpeg_component_info *cx = &x->comp_info[c], *cy = &y->comp_info[c];
    if (cx->h_samp_factor != cy->h_samp_factor || cx->v_samp_factor != cy->v_samp_factor ||
        cx->width_in_blocks != cy->width_in_blocks || cx->height_in_blocks != cy->height_in_blocks) {
      snprintf(reason, reason_size, "component %d sampling differs", c);
      return 1;
    }
    if (!quant_equal(cx->quant_table, cy->quant_table)) {
      snprintf(reason, reason_size, "component %d quantization table differs", c);
      return 1;
    }
    for (JDIMENSION row = 0; row < cx->height_in_blocks; row++) {
      JBLOCKARRAY bx = (*x->mem->access_virt_barray)((j_common_ptr)x, a->coefficients[c], row, 1, FALSE);
      JBLOCKARRAY by = (*y->mem->access_virt_barray)((j_common_ptr)y, b->coefficients[c], row, 1, FALSE);
      if (memcmp(bx[0], by[0], sizeof(JBLOCK) * cx->width_in_blocks) != 0) {
        snprintf(reason, reason_size, "component %d coefficients differ at block row %u", c, (unsigned)row);
        return 1;
      }
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--version") == 0) {
    printf("dietimage-jpegcheck 1.0.0 (mozjpeg %s)\n", "4.1.5");
    return 0;
  }
  if (argc != 4 || strcmp(argv[1], "compare") != 0) {
    fprintf(stderr, "usage: dietimage-jpegcheck compare <a.jpg> <b.jpg>\n");
    return 2;
  }
  Reader a, b;
  int status;
  char reason[160] = "";
  int opened_a = open_reader(&a, argv[2]);
  int opened_b = opened_a ? open_reader(&b, argv[3]) : 0;
  if (!opened_a || !opened_b) {
    close_reader(&a);
    if (opened_a) close_reader(&b);
    fprintf(stderr, "dietimage-jpegcheck: unreadable JPEG\n");
    return 3;
  }
  if (setjmp(a.error.escape) || setjmp(b.error.escape)) {
    fprintf(stderr, "dietimage-jpegcheck: corrupt JPEG data\n");
    status = 3;
  } else {
    status = compare(&a, &b, reason, sizeof reason);
    if (status == 0) printf("{\"identical\":true}\n");
    else printf("{\"identical\":false,\"reason\":\"%s\"}\n", reason);
  }
  close_reader(&a);
  close_reader(&b);
  return status;
}
