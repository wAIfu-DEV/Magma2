#include "magma_mod.h"

#include <inttypes.h>
#include <stdio.h>

#ifndef MAGMA_HOOK_SYMBOL
#error "Define MAGMA_HOOK_SYMBOL to an exact symbol from the host catalog"
#endif

static uint32_t (*original_transform)(uint32_t value);

static uint32_t replacement_transform(uint32_t value)
{
  const uint32_t original = original_transform(value);
  fprintf(stderr, "example mod: transform(%" PRIu32 ") returned %" PRIu32
                  "\n",
          value, original);
  return original + 1;
}

MAGMA_MOD_EXPORT void magma_mod_init(const MagmaModApi *api, const unsigned char *catalog, size_t catalog_size, uintptr_t image_base)
{
  (void)image_base;

  if (!magma_mod_hook_by_name(api, catalog, catalog_size, MAGMA_HOOK_SYMBOL, (void *)replacement_transform, (void **)&original_transform))
  {
    fputs("example mod: configured symbol is absent or hook installation failed\n", stderr);
    return;
  }

  fputs("example mod: hook installed\n", stderr);
}
