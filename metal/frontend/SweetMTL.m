/*
 * SweetMTL.bundle: Metal for the OnePlus 7T's Adreno 640. Metal.framework loads this bundle when the kernel's
 * IOAcceleratorES names it (xnu 0224, boot-arg sweetmtl=SweetMTL) and makes a device of SweetMTLDevice with
 * -initWithAcceleratorPort:. Each object here is a thin Objective-C face on a metal2vulkan-runtime object
 * (bridge/lib.rs, through sweetmtl.h), which runs on Turnip (libvulkan_freedreno.dylib in this bundle) over
 * sweetdrm and RedwoodGPU.
 *
 * Which processes get a device: those named (one per line) in /var/local/sweetmtl-clients, or any with
 * SWEETMTL=1 in the environment. Every other one gets nil, so QuartzCore stays on OpenGL ES there.
 *
 * Milestone 1: device, queue, shared/private buffers, command buffers, blit fills. Milestone 2: libraries,
 * functions, compute. Milestone 3: textures, samplers, depth/stencil states, render pipelines and passes, blit copies. Any other selector Metal
 * or an app sends is written down once ("SweetMTL: missing -[...]") and answered with zero, so a run names
 * what to write next.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <IOSurface/IOSurfaceRef.h>
#include <mach/mach.h>
#include <libkern/OSByteOrder.h>
#include <os/log.h>
#include <string.h>
#include "sweetmtl.h"

static os_log_t sm_log;

static void
say(NSString *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	if (sm_log == NULL) {
		sm_log = os_log_create("com.sweet.mtl", "SweetMTL");
	}
	os_log(sm_log, "SweetMTL: %{public}s", s.UTF8String);
	smtl_trace(s.UTF8String);
	if (getenv("SWEETMTL_STDERR") != NULL) {
		fprintf(stderr, "SweetMTL: %s\n", s.UTF8String);
	}
}

/* A selector nobody here answers: written down once, answered with zeros (never a crash in a test run). */
#define SWEET_CATCH_ALL \
	- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel \
	{ \
		NSMethodSignature *s = [super methodSignatureForSelector:sel]; \
		return s ? s : [NSMethodSignature signatureWithObjCTypes:"@@:"]; \
	} \
	- (void)forwardInvocation:(NSInvocation *)inv \
	{ \
		static NSMutableSet *said; \
		@synchronized ([NSObject class]) { \
			if (said == nil) said = [NSMutableSet new]; \
			NSString *key = [NSString stringWithFormat:@"%s %s", class_getName([self class]), sel_getName(inv.selector)]; \
			if (![said containsObject:key]) { \
				[said addObject:key]; \
				say(@"missing -[%s %s]", class_getName([self class]), sel_getName(inv.selector)); \
			} \
		} \
		NSUInteger n = inv.methodSignature.methodReturnLength; \
		if (n > 0) { \
			void *zero = calloc(1, n); \
			[inv setReturnValue:zero]; \
			free(zero); \
		} \
	}

@class SweetMTLDevice;

/* ---- buffer ---- */

@interface SweetMTLBuffer : NSObject <MTLBuffer>
@property (nonatomic, readonly) smtl_buffer *b;
@property (nonatomic, readonly) MTLResourceOptions resourceOptions;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@property (nonatomic, copy) void (^noCopyDeallocator)(void *, NSUInteger);   /* newBufferWithBytesNoCopy: */
@property (nonatomic) void *noCopyPointer;
@property (nonatomic) NSUInteger noCopyLength;
@property (nonatomic, strong) id<MTLHeap> heap;             /* made in a heap: keeps it */
@end

@implementation SweetMTLBuffer
- (instancetype)initWith:(smtl_buffer *)b options:(MTLResourceOptions)o device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_b = b;
		_resourceOptions = o;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_buffer_release(_b);
	if (_noCopyDeallocator != nil) {
		_noCopyDeallocator(_noCopyPointer, _noCopyLength);
	}
}
- (void *)contents { return smtl_buffer_contents(_b); }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (NSUInteger)protectionOptions { return 0; }
- (NSUInteger)length { return (NSUInteger)smtl_buffer_length(_b); }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_resourceOptions >> MTLResourceStorageModeShift) & 0xf); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_resourceOptions & 0xf); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (void)didModifyRange:(NSRange)range { (void)range; }
- (NSUInteger)heapOffset { return _heap != nil ? (NSUInteger)smtl_buffer_heap_offset(_b) : 0; }
- (BOOL)isAliasable { return _heap != nil && smtl_resource_is_aliasable(_b, 1); }
- (void)makeAliasable
{
	if (_heap != nil && smtl_resource_make_aliasable(_b, 1) != 0) say(@"buffer makeAliasable: %s", smtl_last_error());
}
SWEET_CATCH_ALL
@end

/* ---- texture (milestone 3) ---- */

@interface SweetMTLTexture : NSObject <MTLTexture>
@property (nonatomic, readonly) smtl_texture *t;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@property (nonatomic, readonly) MTLResourceOptions resourceOptions;
@property (nonatomic) IOSurfaceRef surface;          /* retained; NULL for a texture of its own */
@property (nonatomic) NSUInteger surfacePlane;
@property (nonatomic, copy) void (^noCopyDeallocator)(void *, NSUInteger);   /* newTextureWithBytesNoCopy: */
@property (nonatomic) void *noCopyPointer;
@property (nonatomic) NSUInteger noCopyLength;
@property (nonatomic, strong) id<MTLBuffer> overBuffer;      /* a texture over a buffer's bytes keeps it */
@property (nonatomic) NSUInteger overOffset, overBytesPerRow;
@property (nonatomic, strong) id<MTLHeap> heap;             /* made in a heap: keeps it */
@end

@implementation SweetMTLTexture {
	uint64_t _info[9];
}
- (instancetype)initWith:(smtl_texture *)t options:(MTLResourceOptions)o device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_t = t;
		_resourceOptions = o;
		_device = d;
		smtl_texture_info(t, _info);
	}
	return self;
}
- (void)dealloc
{
	smtl_texture_release(_t);
	if (_surface != NULL) {
		CFRelease(_surface);
	}
	if (_noCopyDeallocator != nil) {
		_noCopyDeallocator(_noCopyPointer, _noCopyLength);
	}
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (NSUInteger)protectionOptions { return 0; }
- (MTLTextureType)textureType { return (MTLTextureType)_info[0]; }
- (MTLPixelFormat)pixelFormat { return (MTLPixelFormat)_info[1]; }
- (NSUInteger)width { return (NSUInteger)_info[2]; }
- (NSUInteger)height { return (NSUInteger)_info[3]; }
- (NSUInteger)depth { return (NSUInteger)_info[4]; }
- (NSUInteger)mipmapLevelCount { return (NSUInteger)_info[5]; }
- (NSUInteger)arrayLength { return (NSUInteger)_info[6]; }
- (NSUInteger)sampleCount { return (NSUInteger)_info[7]; }
- (MTLTextureUsage)usage { return (MTLTextureUsage)_info[8]; }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_resourceOptions >> MTLResourceStorageModeShift) & 0xf); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_resourceOptions & 0xf); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return YES; }
- (BOOL)isShareable { return NO; }
- (BOOL)isSparse { return NO; }
- (id<MTLTexture>)parentTexture { return nil; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)f
{
	smtl_texture *v = smtl_texture_view(_t, (uint32_t)f);
	if (v == NULL) {
		say(@"newTextureViewWithPixelFormat:%lu (of %lu): %s", (unsigned long)f, (unsigned long)_info[1], smtl_last_error());
		return nil;
	}
	SweetMTLTexture *x = [[SweetMTLTexture alloc] initWith:v options:_resourceOptions device:_device];
	if (_surface != NULL) {
		CFRetain(_surface);
		x.surface = _surface;
		x.surfacePlane = _surfacePlane;
	}
	return x;
}
- (id<MTLBuffer>)buffer { return _overBuffer; }
- (NSUInteger)bufferOffset { return _overOffset; }
- (NSUInteger)bufferBytesPerRow { return _overBytesPerRow; }
- (IOSurfaceRef)iosurface { return _surface; }
- (NSUInteger)iosurfacePlane { return _surfacePlane; }
- (id<MTLResource>)rootResource { return self; }
- (NSUInteger)heapOffset { return _heap != nil ? (NSUInteger)smtl_texture_heap_offset(_t) : 0; }
- (BOOL)isAliasable { return _heap != nil && smtl_resource_is_aliasable(_t, 0); }
- (void)makeAliasable
{
	if (_heap != nil && smtl_resource_make_aliasable(_t, 0) != 0) say(@"texture makeAliasable: %s", smtl_last_error());
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes
    bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{
	if (smtl_texture_replace(_t, r.origin.x, r.origin.y, r.origin.z, r.size.width, r.size.height, r.size.depth, level, slice,
	    bytes, bpr, bpi) != 0) {
		say(@"replaceRegion: %s", smtl_last_error());
	}
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level withBytes:(const void *)bytes bytesPerRow:(NSUInteger)bpr
{
	[self replaceRegion:r mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:bpr bytesPerImage:0];
}
- (void)getBytes:(void *)out bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi fromRegion:(MTLRegion)r
    mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
{
	if (smtl_texture_get(_t, out, bpr, bpi, r.origin.x, r.origin.y, r.origin.z, r.size.width, r.size.height, r.size.depth,
	    level, slice) != 0) {
		say(@"getBytes: %s", smtl_last_error());
	}
}
- (void)getBytes:(void *)out bytesPerRow:(NSUInteger)bpr fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level
{
	[self getBytes:out bytesPerRow:bpr bytesPerImage:0 fromRegion:r mipmapLevel:level slice:0];
}
SWEET_CATCH_ALL
@end

/* ---- heap ----
 * QuartzCore (iOS 27) puts its frame surfaces into two 21 MiB heaps; with no heaps it made every surface on its own
 * each frame ("failed to allocate 22020096-byte transient surface heap"), which took most of backboardd's CPU.
 * Resources made here keep their heap (Metal's rule), the heap's memory is metal2vulkan's (bridge/heap.rs). */

@interface SweetMTLHeap : NSObject <MTLHeap>
@property (nonatomic, readonly) smtl_heap *h;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@property (nonatomic, readonly) MTLResourceOptions resourceOptions;
@end

@implementation SweetMTLHeap
- (instancetype)initWith:(smtl_heap *)h options:(MTLResourceOptions)o device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_h = h;
		_resourceOptions = o;
		_device = d;
	}
	return self;
}
- (void)dealloc { smtl_heap_release(_h); }
- (uint64_t)info:(int)i
{
	uint64_t out[4];
	smtl_heap_info(_h, out);
	return out[i];
}
- (NSUInteger)size { return (NSUInteger)[self info:0]; }
- (NSUInteger)usedSize { return (NSUInteger)[self info:1]; }
- (NSUInteger)currentAllocatedSize { return (NSUInteger)[self info:2]; }
- (MTLHeapType)type { return (MTLHeapType)[self info:3]; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment
{
	return (NSUInteger)smtl_heap_max_available(_h, alignment);
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
	return (MTLPurgeableState)smtl_heap_set_purgeable(_h, state);
}
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_resourceOptions >> MTLResourceStorageModeShift) & 0xf); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_resourceOptions & 0xf); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (id<MTLBuffer>)bufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(uint64_t)offset
{
	smtl_buffer *b = smtl_heap_new_buffer(_h, length, options, offset);
	if (b == NULL) {
		say(@"heap newBufferWithLength:%lu: %s", (unsigned long)length, smtl_last_error());
		return nil;
	}
	SweetMTLBuffer *x = [[SweetMTLBuffer alloc] initWith:b options:options device:_device];
	x.heap = self;
	return x;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	return [self bufferWithLength:length options:options offset:UINT64_MAX];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset
{
	return [self bufferWithLength:length options:options offset:offset];
}
- (id<MTLTexture>)textureWithDescriptor:(MTLTextureDescriptor *)t offset:(uint64_t)offset
{
	MTLResourceOptions o = t.resourceOptions;
	smtl_texture *x = smtl_heap_new_texture(_h, (uint32_t)t.textureType, (uint32_t)t.pixelFormat, t.width, t.height,
	    t.depth, t.mipmapLevelCount, t.arrayLength, t.sampleCount, t.usage, o, offset);
	if (x == NULL) {
		say(@"heap newTextureWithDescriptor: (%lux%lu format %lu): %s", (unsigned long)t.width,
		    (unsigned long)t.height, (unsigned long)t.pixelFormat, smtl_last_error());
		return nil;
	}
	SweetMTLTexture *tx = [[SweetMTLTexture alloc] initWith:x options:o device:_device];
	tx.heap = self;
	return tx;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)t
{
	return [self textureWithDescriptor:t offset:UINT64_MAX];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)t offset:(NSUInteger)offset
{
	return [self textureWithDescriptor:t offset:offset];
}
SWEET_CATCH_ALL
@end

/* Textures over a buffer's bytes: newTextureWithDescriptor:offset:bytesPerRow:, and the private
 * newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage: CoreAnimation makes its layer images with (nil
 * from the catch-all left those layers undrawn: holes in the home screen during swipes, 2026-11-13). */
@implementation SweetMTLBuffer (Textures)
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)t offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr
{
	smtl_texture *x = smtl_buffer_texture(self.b, (uint32_t)t.textureType, (uint32_t)t.pixelFormat, t.width, t.height,
	    t.mipmapLevelCount, t.usage, offset, bpr);
	if (x == NULL) {
		say(@"buffer newTextureWithDescriptor: %lux%lu format %lu at %lu, %lu a row: %s", (unsigned long)t.width,
		    (unsigned long)t.height, (unsigned long)t.pixelFormat, (unsigned long)offset, (unsigned long)bpr,
		    smtl_last_error());
		return nil;
	}
	SweetMTLTexture *tx = [[SweetMTLTexture alloc] initWith:x options:self.resourceOptions device:self.device];
	tx.overBuffer = self;
	tx.overOffset = offset;
	tx.overBytesPerRow = bpr;
	return tx;
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)t offset:(NSUInteger)offset
    bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{
	(void)bpi;
	return [self newTextureWithDescriptor:t offset:offset bytesPerRow:bpr];
}
@end

static smtl_texture *
tex(id<MTLTexture> t)
{
	return t ? ((SweetMTLTexture *)t).t : NULL;
}

/* ---- blit encoder ---- */

@interface SweetMTLBlitEncoder : NSObject <MTLBlitCommandEncoder>
@property (nonatomic, readonly) smtl_blit *e;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLBlitEncoder
- (instancetype)initWith:(smtl_blit *)e device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_e = e;
		_device = d;
	}
	return self;
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value
{
	if (_e != NULL && smtl_blit_fill(_e, ((SweetMTLBuffer *)buffer).b, range.location, range.location + range.length, value) != 0) {
		say(@"fillBuffer: %s", smtl_last_error());
	}
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)dst
    destinationOffset:(NSUInteger)dof size:(NSUInteger)size
{
	if (_e != NULL && smtl_blit_copy_buffer(_e, ((SweetMTLBuffer *)src).b, so, ((SweetMTLBuffer *)dst).b, dof, size) != 0) {
		say(@"copyFromBuffer:toBuffer: %s", smtl_last_error());
	}
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)bpr
    sourceBytesPerImage:(NSUInteger)bpi sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
    destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)o
{
	if (_e != NULL && smtl_blit_buffer_to_texture(_e, ((SweetMTLBuffer *)src).b, offset, bpr, bpi, size.width, size.height,
	    size.depth, tex(dst), slice, level, o.x, o.y, o.z) != 0) {
		say(@"copyFromBuffer:toTexture: %s", smtl_last_error());
	}
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)bpr
    sourceBytesPerImage:(NSUInteger)bpi sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
    destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)o
    options:(MTLBlitOption)options
{
	(void)options;
	[self copyFromBuffer:src sourceOffset:offset sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:size toTexture:dst
	    destinationSlice:slice destinationLevel:level destinationOrigin:o];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
    sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)offset
    destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi
{
	if (_e != NULL && smtl_blit_texture_to_buffer(_e, tex(src), slice, level, o.x, o.y, o.z, size.width, size.height,
	    size.depth, ((SweetMTLBuffer *)dst).b, offset, bpr, bpi) != 0) {
		say(@"copyFromTexture:toBuffer: %s", smtl_last_error());
	}
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
    sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)offset
    destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi options:(MTLBlitOption)options
{
	(void)options;
	[self copyFromTexture:src sourceSlice:slice sourceLevel:level sourceOrigin:o sourceSize:size toBuffer:dst
	    destinationOffset:offset destinationBytesPerRow:bpr destinationBytesPerImage:bpi];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
    sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
    destinationOrigin:(MTLOrigin)dorg
{
	if (_e != NULL && smtl_blit_texture_to_texture(_e, tex(src), ss, sl, so.x, so.y, so.z, size.width, size.height, size.depth,
	    tex(dst), ds, dl, dorg.x, dorg.y, dorg.z) != 0) {
		say(@"copyFromTexture:toTexture: %s", smtl_last_error());
	}
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst
{
	BOOL cube = src.textureType == MTLTextureTypeCube || src.textureType == MTLTextureTypeCubeArray;
	NSUInteger slices = src.textureType == MTLTextureType3D ? 1 : src.arrayLength * (cube ? 6 : 1);
	for (NSUInteger level = 0; level < MIN(src.mipmapLevelCount, dst.mipmapLevelCount); level++) {
		MTLSize size = MTLSizeMake(MAX(src.width >> level, (NSUInteger)1), MAX(src.height >> level, (NSUInteger)1),
		    src.textureType == MTLTextureType3D ? MAX(src.depth >> level, (NSUInteger)1) : 1);
		for (NSUInteger slice = 0; slice < slices; slice++) {
			[self copyFromTexture:src sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size
			    toTexture:dst destinationSlice:slice destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
		}
	}
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t
{
	if (_e != NULL && smtl_blit_mipmaps(_e, tex(t)) != 0) {
		say(@"generateMipmapsForTexture: %s", smtl_last_error());
	}
}
- (void)synchronizeResource:(id<MTLResource>)r { (void)r; }
- (void)synchronizeTexture:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l { (void)t; (void)s; (void)l; }
- (void)endEncoding
{
	if (_e != NULL && smtl_blit_end(_e) != 0) {
		say(@"endEncoding: %s", smtl_last_error());
	}
	_e = NULL;
}
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
SWEET_CATCH_ALL
@end

/* ---- library, function, compute pipeline (milestone 2) ---- */

static NSError *
sweet_error(NSString *what)
{
	return [NSError errorWithDomain:@"com.sweet.mtl" code:1
	    userInfo:@{ NSLocalizedDescriptionKey : [NSString stringWithFormat:@"%@: %s", what, smtl_last_error()] }];
}

@interface SweetMTLFunction : NSObject <MTLFunction>
@property (nonatomic, readonly) smtl_function *f;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nonatomic, copy) NSString *name;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLFunction
- (instancetype)initWith:(smtl_function *)f name:(NSString *)name device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_f = f;
		_name = [name copy];
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_function_release(_f);
}
- (MTLFunctionType)functionType
{
	uint32_t t = smtl_function_type(_f);
	return t != 0 ? (MTLFunctionType)t : MTLFunctionTypeKernel;
}
SWEET_CATCH_ALL
@end

@interface SweetMTLLibrary : NSObject <MTLLibrary>
@property (nonatomic, readonly) smtl_library *l;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLLibrary
- (instancetype)initWith:(smtl_library *)l device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_l = l;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_library_release(_l);
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
{
	smtl_function *f = smtl_function_new(_l, name.UTF8String);
	if (f == NULL) {
		say(@"newFunctionWithName:%@: %s", name, smtl_last_error());
		return nil;
	}
	return [[SweetMTLFunction alloc] initWith:f name:name device:_device];
}
/* MTLFunctionConstantValues has no public getter: its private newNamedConstantArray / newIndexedConstantArray
 * (Metal 16.5) give MTLNamedConstantValue / MTLIndexedConstantValue objects with name or index, dataType and data. */
static smtl_constants *
constants_of(MTLFunctionConstantValues *v)
{
	smtl_constants *c = smtl_constants_new();
	SEL named = NSSelectorFromString(@"newNamedConstantArray"), indexed = NSSelectorFromString(@"newIndexedConstantArray");
	if (v == nil) {
		return c;
	}
	if (![v respondsToSelector:named] || ![v respondsToSelector:indexed]) {
		say(@"function constants: %@ has no constant arrays; constants left undefined", [v class]);
		return c;
	}
	NSArray *(*get)(id, SEL) = (NSArray *(*)(id, SEL))objc_msgSend;
	NSUInteger (*number)(id, SEL) = (NSUInteger (*)(id, SEL))objc_msgSend;
	const void *(*bytes)(id, SEL) = (const void *(*)(id, SEL))objc_msgSend;
	NSArray *byName = get(v, named), *byIndex = get(v, indexed);
	for (id k in byName) {
		NSString *name = [k valueForKey:@"name"];
		NSUInteger type = number(k, @selector(dataType));
		if (smtl_constants_name(c, name.UTF8String, (uint32_t)type, bytes(k, NSSelectorFromString(@"data"))) != 0) {
			say(@"function constant %@: %s", name, smtl_last_error());
		}
	}
	for (id k in byIndex) {
		NSUInteger index = number(k, @selector(index));
		NSUInteger type = number(k, @selector(dataType));
		if (smtl_constants_index(c, (uint32_t)index, (uint32_t)type, bytes(k, NSSelectorFromString(@"data"))) != 0) {
			say(@"function constant %lu: %s", (unsigned long)index, smtl_last_error());
		}
	}
	return c;
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values error:(NSError **)error
{
	smtl_constants *c = constants_of(values);
	smtl_function *f = smtl_function_new_constants(_l, name.UTF8String, c);
	smtl_constants_release(c);
	if (f == NULL) {
		say(@"newFunctionWithName:%@ constantValues: %s", name, smtl_last_error());
		if (error) *error = sweet_error(@"newFunctionWithName:constantValues:");
		return nil;
	}
	return [[SweetMTLFunction alloc] initWith:f name:name device:_device];
}
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
    completionHandler:(void (^)(id<MTLFunction>, NSError *))handler
{
	NSError *e = nil;
	id<MTLFunction> f = [self newFunctionWithName:name constantValues:values error:&e];
	handler(f, e);
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)error
{
	if (d.constantValues != nil) {
		return [self newFunctionWithName:d.name constantValues:d.constantValues error:error];
	}
	id<MTLFunction> f = [self newFunctionWithName:d.name];
	if (f == nil && error) *error = sweet_error(@"newFunctionWithDescriptor:");
	return f;
}
SWEET_CATCH_ALL
@end

@interface SweetMTLComputePipeline : NSObject <MTLComputePipelineState>
@property (nonatomic, readonly) smtl_cpipe *p;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLComputePipeline
- (instancetype)initWith:(smtl_cpipe *)p device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_p = p;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_compute_pipeline_release(_p);
}
- (NSUInteger)maxTotalThreadsPerThreadgroup { return smtl_compute_pipeline_max_threads(_p); }
- (NSUInteger)threadExecutionWidth { return smtl_compute_pipeline_width(_p); }
- (NSUInteger)staticThreadgroupMemoryLength { return 0; }
SWEET_CATCH_ALL
@end

@interface SweetMTLComputeEncoder : NSObject <MTLComputeCommandEncoder>
@property (nonatomic, readonly) smtl_compute *e;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLComputeEncoder
- (instancetype)initWith:(smtl_compute *)e device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_e = e;
		_device = d;
	}
	return self;
}
#define SWEET_CALL(call) do { if (_e != NULL && (call) != 0) say(@"%s: %s", __func__, smtl_last_error()); } while (0)
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state
{
	SWEET_CALL(smtl_compute_set_pipeline(_e, ((SweetMTLComputePipeline *)state).p));
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	SWEET_CALL(smtl_compute_set_buffer(_e, buffer ? ((SweetMTLBuffer *)buffer).b : NULL, offset, (uint32_t)index));
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	SWEET_CALL(smtl_compute_set_bytes(_e, bytes, length, (uint32_t)index));
}
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads
{
	SWEET_CALL(smtl_compute_dispatch_groups(_e, groups.width, groups.height, groups.depth, threads.width, threads.height, threads.depth));
}
- (void)dispatchThreads:(MTLSize)threads threadsPerThreadgroup:(MTLSize)per
{
	SWEET_CALL(smtl_compute_dispatch_threads(_e, threads.width, threads.height, threads.depth, per.width, per.height, per.depth));
}
- (void)endEncoding
{
	SWEET_CALL(smtl_compute_end(_e));
	_e = NULL;
}
- (MTLDispatchType)dispatchType { return MTLDispatchTypeSerial; }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
SWEET_CATCH_ALL
@end

/* ---- samplers, depth/stencil states, render pipelines, render encoders (milestone 3) ---- */

@interface SweetMTLSampler : NSObject <MTLSamplerState>
@property (nonatomic, readonly) smtl_sampler *s;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLSampler
- (instancetype)initWith:(smtl_sampler *)s device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_s = s;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_sampler_release(_s);
}
SWEET_CATCH_ALL
@end

@interface SweetMTLDepthStencil : NSObject <MTLDepthStencilState>
@property (nonatomic, readonly) smtl_dsstate *s;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLDepthStencil
- (instancetype)initWith:(smtl_dsstate *)s device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_s = s;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_depth_stencil_release(_s);
}
SWEET_CATCH_ALL
@end

@interface SweetMTLRenderPipeline : NSObject <MTLRenderPipelineState>
@property (nonatomic, readonly) smtl_rpipe *p;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLRenderPipeline
- (instancetype)initWith:(smtl_rpipe *)p device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_p = p;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_render_pipeline_release(_p);
}
- (BOOL)supportIndirectCommandBuffers { return NO; }
SWEET_CATCH_ALL
@end

@interface SweetMTLRenderEncoder : NSObject <MTLRenderCommandEncoder>
@property (nonatomic, readonly) smtl_render *e;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLRenderEncoder
- (instancetype)initWith:(smtl_render *)e device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_e = e;
		_device = d;
	}
	return self;
}
static smtl_buffer *
buf(id<MTLBuffer> b)
{
	return b ? ((SweetMTLBuffer *)b).b : NULL;
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state
{
	SWEET_CALL(smtl_render_set_pipeline(_e, ((SweetMTLRenderPipeline *)state).p));
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_buffer(_e, 0, buf(b), offset, (uint32_t)i));
}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_buffer(_e, 1, buf(b), offset, (uint32_t)i));
}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)b offsets:(const NSUInteger *)o withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setVertexBuffer:b[i] offset:o[i] atIndex:r.location + i];
	}
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained *)b offsets:(const NSUInteger *)o withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setFragmentBuffer:b[i] offset:o[i] atIndex:r.location + i];
	}
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_buffer_offset(_e, 0, offset, (uint32_t)i));
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_buffer_offset(_e, 1, offset, (uint32_t)i));
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)len atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_bytes(_e, 0, bytes, len, (uint32_t)i));
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)len atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_bytes(_e, 1, bytes, len, (uint32_t)i));
}
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_texture(_e, 0, tex(t), (uint32_t)i));
}
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_texture(_e, 1, tex(t), (uint32_t)i));
}
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained *)t withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setFragmentTexture:t[i] atIndex:r.location + i];
	}
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_sampler(_e, 0, s ? ((SweetMTLSampler *)s).s : NULL, (uint32_t)i));
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i
{
	SWEET_CALL(smtl_render_set_sampler(_e, 1, s ? ((SweetMTLSampler *)s).s : NULL, (uint32_t)i));
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)s withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setFragmentSamplerState:s[i] atIndex:r.location + i];
	}
}
- (void)setViewport:(MTLViewport)v
{
	SWEET_CALL(smtl_render_set_viewport(_e, v.originX, v.originY, v.width, v.height, v.znear, v.zfar));
}
- (void)setScissorRect:(MTLScissorRect)r
{
	SWEET_CALL(smtl_render_set_scissor(_e, r.x, r.y, r.width, r.height));
}
- (void)setCullMode:(MTLCullMode)m { SWEET_CALL(smtl_render_set_cull(_e, (uint32_t)m)); }
- (void)setFrontFacingWinding:(MTLWinding)w { SWEET_CALL(smtl_render_set_winding(_e, (uint32_t)w)); }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { SWEET_CALL(smtl_render_set_fill(_e, (uint32_t)m)); }
- (void)setDepthStencilState:(id<MTLDepthStencilState>)s
{
	SWEET_CALL(smtl_render_set_depth_stencil(_e, s ? ((SweetMTLDepthStencil *)s).s : NULL));
}
- (void)setStencilReferenceValue:(uint32_t)v { if (_e != NULL) smtl_render_set_stencil_ref(_e, v, v); }
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b
{
	if (_e != NULL) smtl_render_set_stencil_ref(_e, f, b);
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a
{
	if (_e != NULL) smtl_render_set_blend_color(_e, r, g, b, a);
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
    instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)base
{
	SWEET_CALL(smtl_render_draw(_e, (uint32_t)t, (uint32_t)start, (uint32_t)count, (uint32_t)instances, (uint32_t)base));
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
    instanceCount:(NSUInteger)instances
{
	[self drawPrimitives:t vertexStart:start vertexCount:count instanceCount:instances baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
{
	[self drawPrimitives:t vertexStart:start vertexCount:count instanceCount:1 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)count indexType:(MTLIndexType)it
    indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
    baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance
{
	SWEET_CALL(smtl_render_draw_indexed(_e, (uint32_t)t, (uint32_t)count, (uint32_t)it, buf(ib), offset, (uint32_t)instances,
	    (int32_t)baseVertex, (uint32_t)baseInstance));
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)count indexType:(MTLIndexType)it
    indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
{
	[self drawIndexedPrimitives:t indexCount:count indexType:it indexBuffer:ib indexBufferOffset:offset instanceCount:instances
	    baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)count indexType:(MTLIndexType)it
    indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)offset
{
	[self drawIndexedPrimitives:t indexCount:count indexType:it indexBuffer:ib indexBufferOffset:offset instanceCount:1
	    baseVertex:0 baseInstance:0];
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { (void)r; (void)u; }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s { (void)r; (void)u; (void)s; }
- (void)useHeap:(id<MTLHeap>)h { (void)h; }
- (void)endEncoding
{
	SWEET_CALL(smtl_render_end(_e));
	_e = NULL;
}
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
SWEET_CATCH_ALL
@end

/* ---- command buffer ---- */

@interface SweetMTLCommandBuffer : NSObject <MTLCommandBuffer>
@property (nonatomic, readonly) smtl_cmdbuf *c;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nonatomic, weak) id<MTLCommandQueue> commandQueue;
@property (nullable, copy, atomic) NSString *label;
@property (nonatomic, strong) NSMutableArray *completed;
@property (nonatomic, strong) NSMutableArray *scheduled;
@end

@implementation SweetMTLCommandBuffer
- (instancetype)initWith:(smtl_cmdbuf *)c device:(id<MTLDevice>)d queue:(id<MTLCommandQueue>)q
{
	if ((self = [super init])) {
		_c = c;
		_device = d;
		_commandQueue = q;
		_completed = [NSMutableArray new];
		_scheduled = [NSMutableArray new];
	}
	return self;
}
- (void)dealloc
{
	smtl_cmdbuf_release(_c);
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
	smtl_blit *e = smtl_blit_new(_c);
	if (e == NULL) {
		say(@"blitCommandEncoder: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLBlitEncoder alloc] initWith:e device:_device];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
	smtl_compute *e = smtl_compute_new(_c);
	if (e == NULL) {
		say(@"computeCommandEncoder: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLComputeEncoder alloc] initWith:e device:_device];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d
{
	smtl_rpass *p = smtl_rpass_new();
	for (uint32_t i = 0; i < 8; i++) {
		MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[i];
		if (c.texture == nil) {
			continue;
		}
		MTLClearColor k = c.clearColor;
		smtl_rpass_color(p, i, tex(c.texture), c.level, c.slice, c.depthPlane, (uint32_t)c.loadAction,
		    (uint32_t)c.storeAction, k.red, k.green, k.blue, k.alpha, tex(c.resolveTexture));
	}
	MTLRenderPassDepthAttachmentDescriptor *z = d.depthAttachment;
	if (z.texture != nil) {
		smtl_rpass_depth(p, tex(z.texture), z.level, z.slice, (uint32_t)z.loadAction, (uint32_t)z.storeAction, z.clearDepth);
	}
	MTLRenderPassStencilAttachmentDescriptor *st = d.stencilAttachment;
	if (st.texture != nil) {
		smtl_rpass_stencil(p, tex(st.texture), st.level, st.slice, (uint32_t)st.loadAction, (uint32_t)st.storeAction,
		    st.clearStencil);
	}
	smtl_rpass_size(p, d.renderTargetWidth, d.renderTargetHeight, d.renderTargetArrayLength, d.defaultRasterSampleCount);
	smtl_render *e = smtl_render_new(_c, p);
	smtl_rpass_release(p);
	if (e == NULL) {
		say(@"renderCommandEncoderWithDescriptor: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLRenderEncoder alloc] initWith:e device:_device];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)type
{
	(void)type;
	return [self computeCommandEncoder];
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block
{
	[_scheduled addObject:[block copy]];
}
- (void)commitAndWaitUntilSubmitted { [self commit]; }
- (void)setProtectionOptions:(NSUInteger)o { (void)o; }
- (NSUInteger)protectionOptions { return 0; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)block
{
	[_completed addObject:[block copy]];
}
- (void)commit
{
	if (smtl_cmdbuf_commit(_c) != 0) {
		say(@"commit: %s", smtl_last_error());
	}
	/* scheduled = handed to the GPU, which the commit has done by now */
	for (MTLCommandBufferHandler h in _scheduled) {
		h(self);
	}
	[_scheduled removeAllObjects];
	if (_completed.count != 0) {
		/* M1: completion handlers from a waiting thread (the runtime's own Handler comes later) */
		NSArray *handlers = [_completed copy];
		SweetMTLCommandBuffer *me = self;
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			smtl_cmdbuf_wait(me.c);
			for (MTLCommandBufferHandler h in handlers) {
				h(me);
			}
		});
	}
}
- (void)waitUntilCompleted
{
	if (smtl_cmdbuf_wait(_c) != 0) {
		say(@"waitUntilCompleted: %s", smtl_last_error());
	}
}
- (void)waitUntilScheduled { }
- (void)enqueue { }
- (MTLCommandBufferStatus)status { return (MTLCommandBufferStatus)smtl_cmdbuf_status(_c); }
- (NSError *)error { return nil; }
- (BOOL)retainedReferences { return YES; }
SWEET_CATCH_ALL
@end

/* ---- queue ---- */

@interface SweetMTLQueue : NSObject <MTLCommandQueue>
@property (nonatomic, readonly) smtl_queue *q;
@property (nonatomic, weak) id<MTLDevice> device;
@property (nullable, copy, atomic) NSString *label;
@end

@implementation SweetMTLQueue
- (instancetype)initWith:(smtl_queue *)q device:(id<MTLDevice>)d
{
	if ((self = [super init])) {
		_q = q;
		_device = d;
	}
	return self;
}
- (void)dealloc
{
	smtl_queue_release(_q);
}
- (id<MTLCommandBuffer>)commandBuffer
{
	smtl_cmdbuf *c = smtl_cmdbuf_new(_q);
	if (c == NULL) {
		say(@"commandBuffer: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLCommandBuffer alloc] initWith:c device:_device queue:self];
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
- (void)insertDebugCaptureBoundary { }
/* private setters the window server uses (QuartzCore new_metal_context): dispatch queues and GPU priorities */
- (void)setSubmissionQueue:(dispatch_queue_t)q { (void)q; }
- (void)setCompletionQueue:(dispatch_queue_t)q { (void)q; }
- (void)setGPUPriority:(NSUInteger)p { (void)p; }
- (void)setBackgroundGPUPriority:(NSUInteger)p { (void)p; }
SWEET_CATCH_ALL
@end

/* ---- device ---- */

/*
 * Metal.framework (16.5, the plugin loader at Metal+0x27ba4) takes the class named by MetalPluginClassName only
 * when it is a subclass of its private _MTLDevice (seen 2026-11-13: a plain NSObject class is skipped without a
 * word, so MTLCreateSystemDefaultDevice() gave nil). _MTLDevice is Metal's own class, declared here by hand.
 */
@interface _MTLDevice : NSObject <MTLDevice>
@end

@interface SweetMTLDevice : _MTLDevice <MTLDevice>   /* listed here: MTLAddDevice asserts conformsToProtocol:@protocol(MTLDevice) */
@property (nonatomic, readonly) smtl_device *d;
@end

static bool
process_wanted(void)
{
	const char *env = getenv("SWEETMTL");
	if (env != NULL && env[0] == '1') {
		return true;
	}
	const char *me = getprogname();
	FILE *f = fopen("/var/local/sweetmtl-clients", "r");
	char line[256];
	bool yes = false;
	if (f == NULL) {
		return false;
	}
	while (!yes && fgets(line, sizeof(line), f) != NULL) {
		line[strcspn(line, "\r\n")] = 0;
		yes = line[0] != 0 && strcmp(line, me) == 0;
	}
	fclose(f);
	return yes;
}

@implementation SweetMTLDevice {
	NSString *_name;
}

- (id)initWithAcceleratorPort:(mach_port_t)port
{
	(void)port;
	if (!process_wanted()) {
		say(@"%s: not a client (/var/local/sweetmtl-clients, SWEETMTL=1): no device", getprogname());
		return nil;
	}
	if (!(self = [super init])) {
		return nil;
	}
	NSString *turnip = [[[NSBundle bundleForClass:[SweetMTLDevice class]] bundlePath]
	    stringByAppendingPathComponent:@"libvulkan_freedreno.dylib"];
	const char *override = getenv("SWEETMTL_TURNIP");
	NSDate *t0 = [NSDate date];
	_d = smtl_device_new(override ? override : turnip.fileSystemRepresentation, NULL);
	if (_d == NULL) {
		say(@"no device: %s", smtl_last_error());
		return nil;
	}
	char name[128];
	smtl_device_name(_d, name, sizeof(name));
	_name = [NSString stringWithUTF8String:name];
	say(@"%s: device \"%s\" in %.1f ms", getprogname(), name, -t0.timeIntervalSinceNow * 1000);
	return self;
}
- (void)dealloc
{
	smtl_device_release(_d);
}
- (NSString *)name { return _name; }
- (uint64_t)registryID { return smtl_device_registry_id(_d); }
- (BOOL)isLowPower { return NO; }
- (BOOL)isHeadless { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
- (NSUInteger)maxBufferLength { return 256u << 20; }
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 1024); }
- (id<MTLCommandQueue>)newCommandQueue
{
	smtl_queue *q = smtl_queue_new(_d);
	if (q == NULL) {
		say(@"newCommandQueue: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLQueue alloc] initWith:q device:self];
}
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n
{
	(void)n;
	return [self newCommandQueue];
}
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)hd
{
	/* Off unless SWEETMTL_HEAPS=1: with heaps backboardd drew with visual glitches and no faster (2026-12-01) */
	if (getenv("SWEETMTL_HEAPS") == NULL) {
		return nil;
	}
	smtl_heap *h = smtl_heap_new(_d, (uint64_t)hd.type, hd.size, hd.resourceOptions);
	if (h == NULL) {
		say(@"newHeapWithDescriptor: (type %ld, %lu bytes): %s", (long)hd.type, (unsigned long)hd.size,
		    smtl_last_error());
		return nil;
	}
	say(@"heap of %lu bytes (type %ld)", (unsigned long)hd.size, (long)hd.type);
	return [[SweetMTLHeap alloc] initWith:h options:hd.resourceOptions device:self];
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)t
{
	uint64_t out[2] = { 0, 0 };
	if (smtl_device_heap_texture_size(_d, (uint32_t)t.textureType, (uint32_t)t.pixelFormat, t.width, t.height,
	    t.depth, t.mipmapLevelCount, t.arrayLength, t.sampleCount, t.usage, t.resourceOptions, out) != 0) {
		say(@"heapTextureSizeAndAlignWithDescriptor: %s", smtl_last_error());
	}
	return (MTLSizeAndAlign){ .size = (NSUInteger)out[0], .align = (NSUInteger)out[1] };
}
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	uint64_t out[2] = { 0, 0 };
	smtl_device_heap_buffer_size(_d, length, options, out);
	return (MTLSizeAndAlign){ .size = (NSUInteger)out[0], .align = (NSUInteger)out[1] };
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	smtl_buffer *b = smtl_buffer_new(_d, length, options);
	if (b == NULL) {
		say(@"newBufferWithLength:%lu: %s", (unsigned long)length, smtl_last_error());
		return nil;
	}
	return [[SweetMTLBuffer alloc] initWith:b options:options device:self];
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options
{
	SweetMTLBuffer *b = (SweetMTLBuffer *)[self newBufferWithLength:length options:options];
	if (b != nil && b.contents != NULL) {
		memcpy(b.contents, bytes, length);
	}
	return b;
}
/*
 * iOS 27's metallibs (QuartzCore's default.metallib, 24B119) are fat containers like a universal Mach-O:
 * big-endian 0xcafebabe, nfat, then {cputype, cpusubtype, offset, size, align} per slice. Seen: cputype
 * 0x01000017 at 0x30 (an MTLB AIR library, the part metal2vulkan reads) and 0x01000013 (Apple's GPU binaries).
 * iOS 16 shipped the bare MTLB. Returns the AIR slice, or the input unchanged when it is not fat.
 */
static const uint8_t *
sweet_metallib_air_slice(const uint8_t *p, size_t *len)
{
	if (*len < 8 || OSReadBigInt32(p, 0) != 0xcafebabeu) {
		return p;
	}
	uint32_t n = OSReadBigInt32(p, 4);
	const uint8_t *best = NULL;
	size_t bestlen = 0;
	for (uint32_t i = 0; i < n && 8 + (size_t)(i + 1) * 20 <= *len; i++) {
		const uint8_t *a = p + 8 + (size_t)i * 20;
		uint32_t cpu = OSReadBigInt32(a, 0), off = OSReadBigInt32(a, 8), size = OSReadBigInt32(a, 12);
		if ((size_t)off + size > *len || size < 4 || memcmp(p + off, "MTLB", 4) != 0) {
			continue;
		}
		if (best == NULL || cpu == 0x01000017u) {
			best = p + off;
			bestlen = size;
		}
	}
	if (best == NULL) {
		return p;
	}
	say(@"fat metallib (%u slices, %zu bytes): AIR slice of %zu bytes at +%#zx", n, *len, bestlen,
	    (size_t)(best - p));
	*len = bestlen;
	return best;
}
- (id<MTLLibrary>)newLibraryWithBytes:(const void *)bytes length:(size_t)len error:(NSError **)error
{
	bytes = sweet_metallib_air_slice((const uint8_t *)bytes, &len);
	smtl_library *l = smtl_library_new_data(_d, bytes, len);
	if (l == NULL) {
		say(@"newLibrary (%zu bytes): %s", len, smtl_last_error());
		if (error) *error = sweet_error(@"newLibrary");
		return nil;
	}
	return [[SweetMTLLibrary alloc] initWith:l device:self];
}
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error
{
	const void *bytes = NULL;
	size_t len = 0;
	dispatch_data_t flat = dispatch_data_create_map(data, &bytes, &len);
	id<MTLLibrary> l = [self newLibraryWithBytes:bytes length:len error:error];
	(void)flat;
	return l;
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error
{
	NSData *d = [NSData dataWithContentsOfURL:url options:0 error:error];
	return d ? [self newLibraryWithBytes:d.bytes length:d.length error:error] : nil;
}
- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)error
{
	return [self newLibraryWithURL:[NSURL fileURLWithPath:path] error:error];
}
- (id<MTLLibrary>)newDefaultLibrary
{
	NSString *path = [[NSBundle mainBundle] pathForResource:@"default" ofType:@"metallib"];
	return path ? [self newLibraryWithFile:path error:NULL] : nil;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function error:(NSError **)error
{
	NSDate *t0 = [NSDate date];
	smtl_cpipe *p = smtl_compute_pipeline_new(_d, ((SweetMTLFunction *)function).f);
	if (p == NULL) {
		say(@"newComputePipelineStateWithFunction:%@: %s", function.name, smtl_last_error());
		if (error) *error = sweet_error(@"newComputePipelineState");
		return nil;
	}
	say(@"compute pipeline %@ in %.1f ms", function.name, -t0.timeIntervalSinceNow * 1000);
	return [[SweetMTLComputePipeline alloc] initWith:p device:self];
}
/* The other ways to ask for a compute pipeline. SweetMTLDevice subclasses _MTLDevice, so one it does not define
 * may be answered by the parent and never reach a "missing" line (as newBinaryArchiveWithDescriptor: was).
 * backboardd aborts "Metal failed to build compute pipeline" (CA::OGL::MetalContext::get_compute_pipeline, from
 * calculate_average_luma). Each logs its name and builds through newComputePipelineStateWithFunction:error:.
 * Reflection is answered nil; of a descriptor only computeFunction and label are used. */
- (id<MTLComputePipelineState>)sweetComputePipeline:(id<MTLFunction>)function label:(NSString *)label
    via:(SEL)sel options:(NSUInteger)options error:(NSError **)error
{
	say(@"compute pipeline asked by %s: function %@ (%s), label %@, options %#lx", sel_getName(sel), function.name,
	    function != nil ? class_getName(object_getClass(function)) : "nil", label, (unsigned long)options);
	if (![(id)function isKindOfClass:[SweetMTLFunction class]]) {
		say(@"compute pipeline: not a SweetMTLFunction");
		if (error) *error = [NSError errorWithDomain:@"com.sweet.mtl" code:2
		    userInfo:@{ NSLocalizedDescriptionKey : @"compute pipeline: not a SweetMTLFunction" }];
		return nil;
	}
	id<MTLComputePipelineState> state = [self newComputePipelineStateWithFunction:function error:error];
	if (state != nil && label != nil) {
		((SweetMTLComputePipeline *)state).label = label;
	}
	return state;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
    error:(NSError **)error
{
	if (reflection) *reflection = nil;
	return [self sweetComputePipeline:function label:nil via:_cmd options:options error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
    error:(NSError **)error
{
	if (reflection) *reflection = nil;
	return [self sweetComputePipeline:d.computeFunction label:d.label via:_cmd options:options error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
    error:(NSError **)error
{
	return [self sweetComputePipeline:d.computeFunction label:d.label via:_cmd options:0 error:error];
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function
    completionHandler:(MTLNewComputePipelineStateCompletionHandler)handler
{
	SEL sel = _cmd;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSError *e = nil;
		id<MTLComputePipelineState> s = [self sweetComputePipeline:function label:nil via:sel options:0 error:&e];
		handler(s, s != nil ? nil : e);
	});
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
    completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler
{
	SEL sel = _cmd;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSError *e = nil;
		id<MTLComputePipelineState> s = [self sweetComputePipeline:function label:nil via:sel options:options error:&e];
		handler(s, nil, s != nil ? nil : e);
	});
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)options
    completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler
{
	SEL sel = _cmd;
	id<MTLFunction> function = d.computeFunction;   /* read now: the caller may reuse the descriptor */
	NSString *label = [d.label copy];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSError *e = nil;
		id<MTLComputePipelineState> s = [self sweetComputePipeline:function label:label via:sel options:options error:&e];
		handler(s, nil, s != nil ? nil : e);
	});
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
    completionHandler:(MTLNewComputePipelineStateCompletionHandler)handler
{
	SEL sel = _cmd;
	id<MTLFunction> function = d.computeFunction;
	NSString *label = [d.label copy];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSError *e = nil;
		id<MTLComputePipelineState> s = [self sweetComputePipeline:function label:label via:sel options:0 error:&e];
		handler(s, s != nil ? nil : e);
	});
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)t
{
	MTLResourceOptions o = t.resourceOptions;
	smtl_texture *x = smtl_texture_new(_d, (uint32_t)t.textureType, (uint32_t)t.pixelFormat, t.width, t.height, t.depth,
	    t.mipmapLevelCount, t.arrayLength, t.sampleCount, t.usage, o);
	if (x == NULL) {
		say(@"newTextureWithDescriptor: (%lux%lu format %lu): %s", (unsigned long)t.width, (unsigned long)t.height,
		    (unsigned long)t.pixelFormat, smtl_last_error());
		return nil;
	}
	return [[SweetMTLTexture alloc] initWith:x options:o device:self];
}
/* No-copy buffers and textures over the caller's memory: copied for now (Turnip refuses host pointers and plain
 * memory has no dma-buf), so later CPU writes into that memory do not reach the GPU. The deallocator still runs
 * when the object goes, as Metal runs it. */
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
    deallocator:(void (^)(void *, NSUInteger))deallocator
{
	SweetMTLBuffer *b = (SweetMTLBuffer *)[self newBufferWithBytes:pointer length:length options:options];
	if (b != nil && deallocator != nil) {
		b.noCopyDeallocator = deallocator;
		b.noCopyPointer = pointer;
		b.noCopyLength = length;
	}
	return b;
}
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)pointer length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)t
    deallocator:(void (^)(void *, NSUInteger))deallocator
{
	SweetMTLTexture *x = (SweetMTLTexture *)[self newTextureWithDescriptor:t];
	if (x == nil) {
		return nil;
	}
	NSUInteger rows = t.height * t.depth;
	if (rows != 0 && t.mipmapLevelCount <= 1 && t.arrayLength <= 1) {
		NSUInteger bpr = length / rows;
		[x replaceRegion:MTLRegionMake3D(0, 0, 0, t.width, t.height, t.depth) mipmapLevel:0 slice:0 withBytes:pointer
		    bytesPerRow:bpr bytesPerImage:bpr * t.height];
	} else {
		say(@"newTextureWithBytesNoCopy: %lux%lu, %lu levels, %lu slices: contents not copied", (unsigned long)t.width,
		    (unsigned long)t.height, (unsigned long)t.mipmapLevelCount, (unsigned long)t.arrayLength);
	}
	if (deallocator != nil) {
		x.noCopyDeallocator = deallocator;
		x.noCopyPointer = pointer;
		x.noCopyLength = length;
	}
	return x;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)t iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane
{
	if (surface == NULL) {
		return nil;
	}
	size_t planes = IOSurfaceGetPlaneCount(surface);
	uint8_t *base = IOSurfaceGetBaseAddress(surface);
	uint64_t offset = planes ? (uint64_t)((uint8_t *)IOSurfaceGetBaseAddressOfPlane(surface, plane) - base) : 0;
	uint64_t bpr = planes ? IOSurfaceGetBytesPerRowOfPlane(surface, plane) : IOSurfaceGetBytesPerRow(surface);
	smtl_texture *x = smtl_texture_new_iosurface(_d, (uint32_t)t.textureType, (uint32_t)t.pixelFormat, t.width, t.height,
	    t.mipmapLevelCount, t.usage, IOSurfaceGetID(surface), base, IOSurfaceGetAllocSize(surface), offset, bpr, planes != 0);
	if (x == NULL) {
		say(@"newTextureWithDescriptor:iosurface:%u plane:%lu (%lux%lu format %lu): %s", IOSurfaceGetID(surface),
		    (unsigned long)plane, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat,
		    smtl_last_error());
		return nil;
	}
	SweetMTLTexture *tx = [[SweetMTLTexture alloc] initWith:x options:MTLResourceStorageModeShared device:self];
	CFRetain(surface);
	tx.surface = surface;
	tx.surfacePlane = plane;
	return tx;
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d
{
	smtl_sampler *s = smtl_sampler_new(_d, (uint32_t)d.minFilter, (uint32_t)d.magFilter, (uint32_t)d.mipFilter,
	    (uint32_t)d.sAddressMode, (uint32_t)d.tAddressMode, (uint32_t)d.rAddressMode, d.normalizedCoordinates, d.lodMinClamp,
	    d.lodMaxClamp, (uint32_t)d.maxAnisotropy, (uint32_t)d.compareFunction);
	if (s == NULL) {
		say(@"newSamplerStateWithDescriptor: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLSampler alloc] initWith:s device:self];
}
static smtl_stencil
stencil_of(MTLStencilDescriptor *s)
{
	smtl_stencil o = { (uint32_t)s.stencilCompareFunction, (uint32_t)s.stencilFailureOperation,
		(uint32_t)s.depthFailureOperation, (uint32_t)s.depthStencilPassOperation, s.readMask, s.writeMask };
	return o;
}
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d
{
	smtl_stencil front, back;
	if (d.frontFaceStencil != nil) {
		front = stencil_of(d.frontFaceStencil);
	}
	if (d.backFaceStencil != nil) {
		back = stencil_of(d.backFaceStencil);
	}
	smtl_dsstate *s = smtl_depth_stencil_new(_d, (uint32_t)d.depthCompareFunction, d.depthWriteEnabled,
	    d.frontFaceStencil ? &front : NULL, d.backFaceStencil ? &back : NULL);
	if (s == NULL) {
		say(@"newDepthStencilStateWithDescriptor: %s", smtl_last_error());
		return nil;
	}
	return [[SweetMTLDepthStencil alloc] initWith:s device:self];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error
{
	NSDate *t0 = [NSDate date];
	smtl_rpdesc *p = smtl_rpdesc_new(((SweetMTLFunction *)d.vertexFunction).f,
	    d.fragmentFunction ? ((SweetMTLFunction *)d.fragmentFunction).f : NULL);
	for (uint32_t i = 0; i < 8; i++) {
		MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
		if (c.pixelFormat == MTLPixelFormatInvalid) {
			continue;
		}
		smtl_rpdesc_color(p, i, (uint32_t)c.pixelFormat, c.blendingEnabled, (uint32_t)c.sourceRGBBlendFactor,
		    (uint32_t)c.destinationRGBBlendFactor, (uint32_t)c.rgbBlendOperation, (uint32_t)c.sourceAlphaBlendFactor,
		    (uint32_t)c.destinationAlphaBlendFactor, (uint32_t)c.alphaBlendOperation, (uint32_t)c.writeMask);
	}
	smtl_rpdesc_depth_stencil(p, (uint32_t)d.depthAttachmentPixelFormat, (uint32_t)d.stencilAttachmentPixelFormat,
	    (uint32_t)d.rasterSampleCount);
	MTLVertexDescriptor *v = d.vertexDescriptor;
	for (uint32_t i = 0; v != nil && i < 31; i++) {
		MTLVertexAttributeDescriptor *a = v.attributes[i];
		if (a.format != MTLVertexFormatInvalid) {
			smtl_rpdesc_vertex_attribute(p, i, (uint32_t)a.format, (uint32_t)a.offset, (uint32_t)a.bufferIndex);
		}
		MTLVertexBufferLayoutDescriptor *l = v.layouts[i];
		if (l.stride != 0) {
			smtl_rpdesc_vertex_layout(p, i, (uint32_t)l.stride, (uint32_t)l.stepFunction, (uint32_t)l.stepRate);
		}
	}
	smtl_rpipe *r = smtl_render_pipeline_new(_d, p);
	smtl_rpdesc_release(p);
	if (r == NULL) {
		say(@"newRenderPipelineStateWithDescriptor: (%@, %@): %s", d.vertexFunction.name, d.fragmentFunction.name,
		    smtl_last_error());
		if (error) *error = sweet_error(@"newRenderPipelineState");
		return nil;
	}
	say(@"render pipeline %@ / %@ in %.1f ms", d.vertexFunction.name, d.fragmentFunction.name, -t0.timeIntervalSinceNow * 1000);
	return [[SweetMTLRenderPipeline alloc] initWith:r device:self];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d
    options:(MTLPipelineOption)o reflection:(MTLAutoreleasedRenderPipelineReflection *)refl error:(NSError **)error
{
	(void)o;
	if (refl) *refl = nil;
	return [self newRenderPipelineStateWithDescriptor:d error:error];
}
- (BOOL)supportsTextureSampleCount:(NSUInteger)n { return n == 1 || n == 2 || n == 4; }
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)f { (void)f; return 64; }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)f { (void)f; return 64; }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier1; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
/* Private device getters QuartzCore's Metal renderer reads (zero from the catch-all would mean "no textures") */
- (NSUInteger)maxTextureWidth2D { return 16384; }
- (NSUInteger)maxTextureHeight2D { return 16384; }
- (NSUInteger)maxColorAttachments { return 8; }
- (NSUInteger)maxFragmentTextures { return 31; }
- (NSUInteger)maxFragmentSamplers { return 16; }
- (NSUInteger)minConstantBufferAlignmentBytes { return 256; }
- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes { return 64; }
- (BOOL)supportsMemorylessRenderTargets { return NO; }
- (BOOL)supportsNativeHardwareFP16 { return NO; }
- (BOOL)supportsRasterOrderGroups { return NO; }
- (BOOL)supportsSIMDGroup { return NO; }
- (BOOL)supportsTileShaders { return NO; }
- (BOOL)supportsYCBCRFormats12 { return NO; }
- (BOOL)supportsYCBCRPackedFormats12 { return NO; }
- (BOOL)supportsExtendedXR10Formats { return NO; }
- (NSString *)vendorName { return @"Qualcomm"; }
- (BOOL)supportsFeatureSet:(MTLFeatureSet)f
{
	return f == MTLFeatureSet_iOS_GPUFamily1_v1 || f == MTLFeatureSet_iOS_GPUFamily1_v2 ||
	    f == MTLFeatureSet_iOS_GPUFamily1_v3 || f == MTLFeatureSet_iOS_GPUFamily1_v4 ||
	    f == MTLFeatureSet_iOS_GPUFamily2_v1 || f == MTLFeatureSet_iOS_GPUFamily2_v2 ||
	    f == MTLFeatureSet_iOS_GPUFamily2_v3 || f == MTLFeatureSet_iOS_GPUFamily2_v4 ||
	    f == MTLFeatureSet_iOS_GPUFamily3_v1 || f == MTLFeatureSet_iOS_GPUFamily3_v2 ||
	    f == MTLFeatureSet_iOS_GPUFamily3_v3;
}
/* Apple's precompiled pipelines (QuartzCore's default.pipelinelib) are AGX binaries: none here. _MTLDevice's own
 * method crashed in MTLPipelineLibraryBuilder (seen 2026-11-13, backboardd with camtl=1); nil makes CA compile
 * its pipelines from default.metallib. */
- (id)newPipelineLibraryWithFilePath:(NSString *)path error:(NSError **)error
{
	say(@"newPipelineLibraryWithFilePath:%@: none (no AGX binaries)", path.lastPathComponent);
	if (error) *error = sweet_error(@"newPipelineLibraryWithFilePath:");
	return nil;
}
/* iOS 27's QuartzCore (CA::OGL::new_metal_context) opens a binary archive of precompiled pipelines. _MTLDevice's
 * own method builds an _MTLBinaryArchive whose header load asks +[MTLLoader sliceIDForDevice:...] for this device's
 * GPU slice; there is none and MTLReportFailure aborts backboardd (boot 28q, 3x, then launchd reboots). Same answer
 * as for pipeline libraries: none, CA compiles from default.metallib. */
- (id)newBinaryArchiveWithDescriptor:(id)descriptor error:(NSError **)error
{
	(void)descriptor;
	say(@"newBinaryArchiveWithDescriptor: none (no AGX binaries)");
	if (error) *error = sweet_error(@"newBinaryArchiveWithDescriptor:");
	return nil;
}
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error
{
	NSURL *u = [bundle URLForResource:@"default" withExtension:@"metallib"];
	if (u == nil) {
		if (error) *error = sweet_error(@"newDefaultLibraryWithBundle:");
		return nil;
	}
	return [self newLibraryWithURL:u error:error];
}
- (BOOL)supportsFamily:(MTLGPUFamily)family
{
	return family == MTLGPUFamilyApple1 || family == MTLGPUFamilyApple2 || family == MTLGPUFamilyApple3 ||
	    family == MTLGPUFamilyCommon1 || family == MTLGPUFamilyCommon2;
}
SWEET_CATCH_ALL
@end
