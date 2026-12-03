//! MTLHeap: QuartzCore on iOS 27 puts its frame surfaces into two heaps of 21 MiB ("transient" and "persistent"
//! surface heaps). Without heaps it logged "Context 1 failed to allocate 22020096-byte transient surface heap" every
//! frame or so and made every surface on its own, which cost backboardd most of its CPU time (malloc, objc, locks,
//! ~830 buffers named per submission; profile of boot 30c). metal2vulkan's runtime has heaps; these are their C faces.
//!
//! Texture descriptors cross as in `smtl_texture_new`; `offset` = u64::MAX means "no offset" (an automatic heap
//! places the resource itself, a placement heap needs one).

use crate::fail;
use metal2vulkan::metal::{PixelFormat, TextureType, TextureUsage};
use metal2vulkan_runtime::{Buffer, Device, Heap, HeapDescriptor, HeapType, PurgeableState, Texture, TextureDescriptor};
use std::ptr;

const NO_OFFSET: u64 = u64::MAX;

fn boxed<T, E: std::fmt::Display>(what: &str, r: Result<T, E>) -> *mut T {
    match r {
        Ok(v) => Box::into_raw(Box::new(v)),
        Err(e) => {
            fail(what, e);
            ptr::null_mut()
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn texture_descriptor(
    what: &str, texture_type: u32, pixel_format: u32, width: u64, height: u64, depth: u64, mipmaps: u64,
    array_length: u64, samples: u64, usage: u64, options: u64,
) -> Option<TextureDescriptor> {
    let mut t = TextureDescriptor::default();
    t.texture_type = match TextureType::try_from(texture_type) {
        Ok(x) => x,
        Err(e) => {
            fail(what, e);
            return None;
        }
    };
    t.pixel_format = match PixelFormat::try_from(pixel_format) {
        Ok(x) => x,
        Err(e) => {
            fail(what, e);
            return None;
        }
    };
    t.width = width.max(1);
    t.height = height.max(1);
    t.depth = depth.max(1);
    t.mipmap_level_count = mipmaps.max(1);
    t.array_length = array_length.max(1);
    t.sample_count = samples.max(1);
    t.usage = match TextureUsage::try_from((usage & 0x37) as u32) {
        Ok(x) => x,
        Err(e) => {
            fail(what, e);
            return None;
        }
    };
    t.resource_options = crate::resource_options(options);
    Some(t)
}

/// newHeapWithDescriptor: (type 0 automatic, 1 placement, 2 sparse; size; resourceOptions).
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_new(d: *const Device, heap_type: u64, size: u64, options: u64) -> *mut Heap {
    let ty = match HeapType::from_raw(heap_type) {
        Ok(t) => t,
        Err(e) => {
            fail("new_heap", e);
            return ptr::null_mut();
        }
    };
    boxed("new_heap", (*d).new_heap(&HeapDescriptor::new(ty, size, crate::resource_options(options))))
}

#[no_mangle]
pub unsafe extern "C" fn smtl_heap_release(h: *mut Heap) {
    if !h.is_null() {
        drop(Box::from_raw(h));
    }
}

/// out[4]: size, usedSize, currentAllocatedSize, type.
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_info(h: *const Heap, out: *mut u64) {
    let h = &*h;
    *out = h.size();
    *out.add(1) = h.used_size();
    *out.add(2) = h.current_allocated_size();
    *out.add(3) = h.heap_type().raw();
}

/// maxAvailableSizeWithAlignment: (0 when refused).
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_max_available(h: *const Heap, alignment: u64) -> u64 {
    match (*h).max_available_size(alignment) {
        Ok(n) => n,
        Err(e) => {
            fail("max_available_size", e);
            0
        }
    }
}

/// setPurgeableState: with Metal's raw states; the previous state's raw value (2, non-volatile, when refused).
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_set_purgeable(h: *const Heap, state: u64) -> u64 {
    let s = match PurgeableState::from_raw(state) {
        Ok(s) => s,
        Err(e) => {
            fail("set_purgeable_state", e);
            return 2;
        }
    };
    match (*h).set_purgeable_state(s) {
        Ok(old) => old.raw(),
        Err(e) => {
            fail("set_purgeable_state", e);
            2
        }
    }
}

/// newBufferWithLength:options: / newBufferWithLength:options:offset: of a heap.
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_new_buffer(h: *const Heap, length: u64, options: u64, offset: u64) -> *mut Buffer {
    let o = crate::resource_options(options);
    if offset == NO_OFFSET {
        boxed("heap new_buffer", (*h).new_buffer(length, o))
    } else {
        boxed("heap new_buffer_at_offset", (*h).new_buffer_at_offset(length, o, offset))
    }
}

/// newTextureWithDescriptor: / newTextureWithDescriptor:offset: of a heap.
#[no_mangle]
pub unsafe extern "C" fn smtl_heap_new_texture(
    h: *const Heap, texture_type: u32, pixel_format: u32, width: u64, height: u64, depth: u64, mipmaps: u64,
    array_length: u64, samples: u64, usage: u64, options: u64, offset: u64,
) -> *mut Texture {
    let Some(t) = texture_descriptor(
        "heap new_texture", texture_type, pixel_format, width, height, depth, mipmaps, array_length, samples, usage,
        options,
    ) else {
        return ptr::null_mut();
    };
    if offset == NO_OFFSET {
        boxed("heap new_texture", (*h).new_texture(&t))
    } else {
        boxed("heap new_texture_at_offset", (*h).new_texture_at_offset(&t, offset))
    }
}

/// heapTextureSizeAndAlignWithDescriptor: into out[2] (size, align); 0 or -1.
#[no_mangle]
pub unsafe extern "C" fn smtl_device_heap_texture_size(
    d: *const Device, texture_type: u32, pixel_format: u32, width: u64, height: u64, depth: u64, mipmaps: u64,
    array_length: u64, samples: u64, usage: u64, options: u64, out: *mut u64,
) -> i32 {
    let Some(t) = texture_descriptor(
        "heap_texture_size_and_align", texture_type, pixel_format, width, height, depth, mipmaps, array_length,
        samples, usage, options,
    ) else {
        return -1;
    };
    match (*d).heap_texture_size_and_align(&t) {
        Ok(sa) => {
            *out = sa.size;
            *out.add(1) = sa.align;
            0
        }
        Err(e) => fail("heap_texture_size_and_align", e),
    }
}

/// heapBufferSizeAndAlignWithLength:options: into out[2].
#[no_mangle]
pub unsafe extern "C" fn smtl_device_heap_buffer_size(d: *const Device, length: u64, options: u64, out: *mut u64) {
    let sa = (*d).heap_buffer_size_and_align(length, crate::resource_options(options));
    *out = sa.size;
    *out.add(1) = sa.align;
}

/// heapOffset of a texture / buffer made in a heap (0 otherwise).
#[no_mangle]
pub unsafe extern "C" fn smtl_texture_heap_offset(t: *const Texture) -> u64 {
    (*t).heap_offset()
}

#[no_mangle]
pub unsafe extern "C" fn smtl_buffer_heap_offset(b: *const Buffer) -> u64 {
    (*b).heap_offset()
}

/// makeAliasable / isAliasable (kind 0 texture, 1 buffer).
#[no_mangle]
pub unsafe extern "C" fn smtl_resource_make_aliasable(p: *const std::ffi::c_void, kind: u32) -> i32 {
    let r = if kind == 0 { (*(p as *const Texture)).make_aliasable() } else { (*(p as *const Buffer)).make_aliasable() };
    match r {
        Ok(()) => 0,
        Err(e) => fail("make_aliasable", e),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_resource_is_aliasable(p: *const std::ffi::c_void, kind: u32) -> bool {
    if kind == 0 { (*(p as *const Texture)).is_aliasable() } else { (*(p as *const Buffer)).is_aliasable() }
}
