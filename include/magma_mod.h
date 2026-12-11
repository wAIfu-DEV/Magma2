#ifndef MAGMA_MOD_H
#define MAGMA_MOD_H

#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#define MAGMA_MOD_EXPORT __declspec(dllexport)
#else
#define MAGMA_MOD_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Each record is: UTF-8 name + NUL, UTF-8 signature + NUL, little-endian
   u64 RVA, then u8 detour span. */
typedef struct MagmaModApi {
  void *context;
  /* Installs an x86-64 entry detour and returns a callable trampoline in
     *original. Returns zero when the name is absent, already hooked, or the
     patch fails. The prototype allows one hook per target and does not chain. */
  int (*hook)(void *context, const char *function_name, void *replacement,
              void **original);
} MagmaModApi;

/* A non-owning view over the catalog bytes supplied to magma_mod_init. */
typedef struct MagmaModCatalog {
  const unsigned char *data;
  size_t size;
  uint32_t count;
} MagmaModCatalog;

/* A decoded record. name and signature point into the catalog storage. */
typedef struct MagmaModHookRecord {
  const char *name;
  const char *signature;
  uint64_t rva;
  uint8_t patch_span;
} MagmaModHookRecord;

/* Iterator state for allocation-free catalog enumeration. */
typedef struct MagmaModCatalogIterator {
  const MagmaModCatalog *catalog;
  const unsigned char *cursor;
  uint32_t remaining;
} MagmaModCatalogIterator;

static inline int magma_mod_catalog_next(MagmaModCatalogIterator *iterator,
                                         MagmaModHookRecord *out);

static inline uint32_t magma_mod_read_u32le(const unsigned char *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
         ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t magma_mod_read_u64le(const unsigned char *p) {
  uint64_t value = 0;
  for (unsigned i = 0; i < 8; ++i)
    value |= (uint64_t)p[i] << (i * 8);
  return value;
}

/* Returns nonzero for a well-formed catalog. The view does not own its bytes. */
static inline int magma_mod_catalog_open(MagmaModCatalog *out,
                                         const unsigned char *data,
                                         size_t size) {
  if (!out || !data || size < 4)
    return 0;

  out->data = data;
  out->size = size;
  out->count = magma_mod_read_u32le(data);

  MagmaModCatalogIterator iterator;
  iterator.catalog = out;
  iterator.cursor = data + 4;
  iterator.remaining = out->count;
  MagmaModHookRecord record;
  for (uint32_t i = 0; i < out->count; ++i) {
    if (magma_mod_catalog_next(&iterator, &record) != 1)
      return 0;
  }
  return iterator.cursor == data + size;
}

/* Returns 1 for a record, 0 at end, and -1 for malformed iterator input. */
static inline int magma_mod_catalog_next(MagmaModCatalogIterator *iterator,
                                         MagmaModHookRecord *out) {
  if (!iterator || !iterator->catalog || !iterator->cursor || !out)
    return -1;
  if (!iterator->catalog->data || iterator->catalog->size < 4)
    return -1;
  if (iterator->remaining == 0)
    return 0;

  const unsigned char *end = iterator->catalog->data + iterator->catalog->size;
  if (iterator->cursor >= end)
    return -1;

  const unsigned char *name = iterator->cursor;
  const unsigned char *terminator = name;
  while (terminator < end && *terminator != 0)
    ++terminator;
  if (terminator == end)
    return -1;

  const unsigned char *signature = terminator + 1;
  const unsigned char *signature_terminator = signature;
  while (signature_terminator < end && *signature_terminator != 0)
    ++signature_terminator;
  if (signature_terminator == end ||
      (size_t)(end - (signature_terminator + 1)) < 9)
    return -1;

  out->name = (const char *)name;
  out->signature = (const char *)signature;
  out->rva = magma_mod_read_u64le(signature_terminator + 1);
  out->patch_span = signature_terminator[9];
  iterator->cursor = signature_terminator + 10;
  --iterator->remaining;
  return 1;
}

static inline int magma_mod_name_equal(const char *left, const char *right) {
  if (!left || !right)
    return 0;
  while (*left && *right && *left == *right) {
    ++left;
    ++right;
  }
  return *left == *right;
}

/* Finds an exact symbol name. The returned name points into the catalog. */
static inline int magma_mod_catalog_find(const MagmaModCatalog *catalog,
                                         const char *name,
                                         MagmaModHookRecord *out) {
  if (!catalog || !catalog->data || catalog->size < 4 || !name || !out)
    return 0;

  MagmaModCatalogIterator iterator;
  iterator.catalog = catalog;
  iterator.cursor = catalog->data + 4;
  iterator.remaining = catalog->count;
  MagmaModHookRecord record;
  int next;
  while ((next = magma_mod_catalog_next(&iterator, &record)) == 1) {
    if (magma_mod_name_equal(record.name, name)) {
      *out = record;
      return 1;
    }
  }
  return 0;
}

/* Convenience helper: validates the catalog, finds name, and installs hook. */
static inline int magma_mod_hook_by_name(const MagmaModApi *api,
                                         const unsigned char *catalog_data,
                                         size_t catalog_size,
                                         const char *name,
                                         void *replacement,
                                         void **original) {
  MagmaModCatalog catalog;
  MagmaModHookRecord record;
  if (!api || !api->hook ||
      !magma_mod_catalog_open(&catalog, catalog_data, catalog_size) ||
      !magma_mod_catalog_find(&catalog, name, &record))
    return 0;
  return api->hook(api->context, record.name, replacement, original);
}

/* Export this symbol from a native mod. The host keeps the catalog storage and
   loaded mod library alive for the process lifetime. */
MAGMA_MOD_EXPORT void magma_mod_init(const MagmaModApi *api,
                                     const unsigned char *catalog,
                                     size_t catalog_size,
                                     uintptr_t image_base);

#ifdef __cplusplus
}
#endif

#endif
