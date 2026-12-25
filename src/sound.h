// miniaudio for one C file: each compiles the part that it uses, for itself.
#define MA_API static
#define MA_NO_ENCODING
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_GENERATION
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { rate = 48000, channels = 2 };

// What miniaudio frees held sound.
typedef union {
    size_t size;
    max_align_t align;
} Head;

static void *take(size_t size, void *user) {
    (void)user;
    if (size > SIZE_MAX - sizeof(Head)) return NULL;
    Head *head = malloc(sizeof *head + size);
    if (!head) return NULL;
    head->size = size;
    return head + 1;
}

static void give(void *memory, void *user) {
    (void)user;
    if (!memory) return;
    Head *head = (Head *)memory - 1;
    volatile unsigned char *bytes = memory;
    for (size_t i = 0; i < head->size; i++) bytes[i] = 0;
    free(head);
}

static void *change(void *memory, size_t size, void *user) {
    void *fresh = take(size, user);
    if (!fresh || !memory) return fresh;
    size_t old = ((Head *)memory - 1)->size;
    memcpy(fresh, memory, old < size ? old : size);
    give(memory, user);
    return fresh;
}

static const ma_allocation_callbacks wiping = {NULL, take, change, give};
