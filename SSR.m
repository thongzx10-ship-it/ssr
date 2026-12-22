// libssr.dylib - experimental screen-space reflections, post process before present
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

static id<MTLTexture> gDepth, gDepthCopy, gColorCopy;
static id<MTLRenderPipelineState> gPSO;
static NSObject *gLock;
static id<MTLCommandQueue> gQueue;
static char kDone;

static int nDepth, nPick, nPresent, nRun;
static NSString *gLast = @"-", *gSeen = @"-";

static void Log(NSString *s) {
    gLast = s;
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ssr.log"];
    FILE *f = fopen(p.UTF8String, "a");
    if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
}
#define LOG_ONCE(...) do { static dispatch_once_t o; dispatch_once(&o, ^{ Log([NSString stringWithFormat:__VA_ARGS__]); }); } while (0)

static NSString *const kShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; };\n"
"vertex V vs(uint i [[vertex_id]]) {\n"
"  float2 uv = float2((i << 1) & 2, i & 2);\n"
"  return { float4(uv * float2(2,-2) + float2(-1,1), 0, 1), uv };\n"
"}\n"
"constexpr sampler sl(filter::linear, address::clamp_to_edge);\n"
"constexpr sampler sn(filter::nearest, address::clamp_to_edge);\n"
"constant float T = 0.466;\n" // tan(fov/2), about 50 deg vertical
// reversed Z: view distance is proportional to 1/depth
"static float3 viewPos(float2 uv, float d, float a) {\n"
"  float z = 1.0 / max(d, 1e-6);\n"
"  return float3((uv.x*2-1)*a*T*z, (1-uv.y*2)*T*z, z);\n"
"}\n"
"fragment float4 fs(V in [[stage_in]], texture2d<float> col [[texture(0)]], depth2d<float> dep [[texture(1)]]) {\n"
"  float4 base = col.sample(sl, in.uv);\n"
"  if (abs(in.uv.x - 0.5) < 0.008 && in.uv.y < 0.02) return float4(0,1,0,1);\n"
"  float d = dep.sample(sn, in.uv);\n"
"  if (d <= 1e-5 || in.uv.y < 0.4) return base;\n"
"  float a = float(col.get_width()) / col.get_height();\n"
"  float2 t = 1.0 / float2(dep.get_width(), dep.get_height());\n"
"  float3 P = viewPos(in.uv, d, a);\n"
"  float2 ux = in.uv + float2(t.x, 0), uy = in.uv + float2(0, t.y);\n"
"  float3 dx = viewPos(ux, dep.sample(sn, ux), a) - P;\n"
"  float3 dy = viewPos(uy, dep.sample(sn, uy), a) - P;\n"
"  float3 N = normalize(cross(dx, dy));\n"
"  if (dot(N, P) > 0) N = -N;\n"
"  if (N.y < 0.8) return base;\n" // only flat ground
"  float3 V_ = normalize(P), R = reflect(V_, N);\n"
"  float step = P.z * 0.04;\n"
"  float3 q = P;\n"
"  for (int i = 0; i < 40; i++) {\n"
"    q += R * step; step *= 1.07;\n"
"    if (q.z <= 0) break;\n"
"    float2 uv = float2(q.x/(q.z*a*T), -q.y/(q.z*T)) * 0.5 + 0.5;\n"
"    if (any(uv < 0) || any(uv > 1)) break;\n"
"    float sd = dep.sample(sn, uv);\n"
"    if (sd <= 1e-5) continue;\n"
"    float diff = q.z - 1.0 / sd;\n"
"    if (diff > 0 && diff < step * 1.5) {\n"
"      float2 e = smoothstep(float2(0.0), float2(0.1), uv) * smoothstep(float2(0.0), float2(0.1), 1.0 - uv);\n"
"      float fres = pow(1 - saturate(dot(-V_, N)), 3.0);\n"
"      float k = e.x * e.y * (0.15 + 0.6 * fres);\n" // strength
"      return float4(mix(base.rgb, col.sample(sl, uv).rgb, k), base.a);\n"
"    }\n"
"  }\n"
"  return base;\n"
"}\n";

static id<MTLTexture> Clone(id<MTLDevice> dev, id<MTLTexture> src, id<MTLTexture> old) {
    if (old && old.width == src.width && old.height == src.height && old.pixelFormat == src.pixelFormat) return old;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
        width:src.width height:src.height mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

static void Apply(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable) {
    nPresent++;
    if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
    id<MTLTexture> target = ((id<CAMetalDrawable>)drawable).texture;
    id<MTLTexture> depth;
    objc_setAssociatedObject(drawable, &kDone, @YES, OBJC_ASSOCIATION_RETAIN);
    @synchronized (gLock) { depth = gDepth; gDepth = nil; }
    if (!depth || target.framebufferOnly) { LOG_ONCE(@"skip: depth=%d fbOnly=%d", depth != nil, target.framebufferOnly); return; }

    id<MTLDevice> dev = cb.device;
    if (!gPSO) {
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [lib newFunctionWithName:@"vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"fs"];
        p.colorAttachments[0].pixelFormat = target.pixelFormat;
        if (lib) gPSO = [dev newRenderPipelineStateWithDescriptor:p error:&err];
        if (!gPSO) { LOG_ONCE(@"shader error: %@", err); return; }
    }
    gColorCopy = Clone(dev, target, gColorCopy);
    gDepthCopy = Clone(dev, depth, gDepthCopy);
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(target.width, target.height, 1)
             toTexture:gColorCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [b copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(depth.width, depth.height, 1)
             toTexture:gDepthCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [b endEncoding];

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:gPSO];
    [e setFragmentTexture:gColorCopy atIndex:0];
    [e setFragmentTexture:gDepthCopy atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    nRun++;
    LOG_ONCE(@"SSR running, depth %lux%lu", (unsigned long)depth.width, (unsigned long)depth.height);
}

static IMP Hook(Class c, SEL s, id block) {
    Method m = class_getInstanceMethod(c, s);
    if (!m) return NULL;
    return method_setImplementation(m, imp_implementationWithBlock(block));
}

static void Direct(id d) {
    if (objc_getAssociatedObject(d, &kDone) || !gQueue) return;
    id<MTLCommandBuffer> cb = [gQueue commandBuffer];
    Apply(cb, d);
    [cb commit];
}

static void HookDrawable(Class c) {
    SEL a = @selector(present);
    __block IMP oa = NULL;
    oa = Hook(c, a, ^(id self) { Direct(self); ((void (*)(id, SEL))oa)(self, a); });
    SEL b = @selector(presentAtTime:);
    __block IMP ob = NULL;
    ob = Hook(c, b, ^(id self, CFTimeInterval t) { Direct(self); ((void (*)(id, SEL, CFTimeInterval))ob)(self, b, t); });
    SEL m = @selector(presentAfterMinimumDuration:);
    __block IMP om = NULL;
    om = Hook(c, m, ^(id self, CFTimeInterval t) { Direct(self); ((void (*)(id, SEL, CFTimeInterval))om)(self, m, t); });
}

static void ShowStatus(void) {
    static CATextLayer *text;
    text = [CATextLayer layer];
    text.frame = CGRectMake(60, 24, 640, 48);
    text.fontSize = 12;
    text.contentsScale = 3;
    text.shadowOpacity = 1;
    text.zPosition = 10000;
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        id app = [NSClassFromString(@"UIApplication") valueForKey:@"sharedApplication"];
        id window = [[app valueForKey:@"windows"] lastObject];
        CALayer *root = [window valueForKey:@"layer"];
        if (root && text.superlayer != root) [root addSublayer:text];
        text.string = [NSString stringWithFormat:@"SSR v3  depth=%d pick=%d present=%d run=%d\n%@\n%@", nDepth, nPick, nPresent, nRun, gSeen, gLast];
    }];
}

__attribute__((constructor)) static void Init(void) {
    @autoreleasepool {
        gLock = [NSObject new];
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandBuffer> sample = [[dev newCommandQueue] commandBuffer];
        Class cls = object_getClass(sample);

        // find the main scene depth: largest landscape, non-MSAA D32 target
        SEL enc = @selector(renderCommandEncoderWithDescriptor:);
        __block IMP oEnc = NULL;
        oEnc = Hook(cls, enc, ^id(id self, MTLRenderPassDescriptor *d) {
            id<MTLTexture> t = d.depthAttachment.texture;
            if (t) {
                nDepth++;
                if (t.width >= 640 && t.width * 2 > t.height * 3)
                    gSeen = [NSString stringWithFormat:@"%lux%lu f%lu s%lu m%lu", (unsigned long)t.width, (unsigned long)t.height,
                             (unsigned long)t.pixelFormat, (unsigned long)t.sampleCount, (unsigned long)t.storageMode];
            }
            if (t && t.textureType == MTLTextureType2D && t.width >= 640 && t.width * 2 > t.height * 3 &&
                (t.pixelFormat == MTLPixelFormatDepth32Float || t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) &&
                t.storageMode != MTLStorageModeMemoryless) {
                nPick++;
                d.depthAttachment.storeAction = MTLStoreActionStore;
                @synchronized (gLock) {
                    gQueue = [(id<MTLCommandBuffer>)self commandQueue];
                    if (!gDepth || t.width * t.height >= gDepth.width * gDepth.height) gDepth = t;
                }
            }
            return ((id (*)(id, SEL, id))oEnc)(self, enc, d);
        });

        SEL p1 = @selector(presentDrawable:);
        __block IMP o1 = NULL;
        o1 = Hook(cls, p1, ^(id self, id<MTLDrawable> d) {
            Apply(self, d);
            ((void (*)(id, SEL, id))o1)(self, p1, d);
        });
        SEL p2 = @selector(presentDrawable:afterMinimumDuration:);
        __block IMP o2 = NULL;
        o2 = Hook(cls, p2, ^(id self, id<MTLDrawable> d, CFTimeInterval t) {
            Apply(self, d);
            ((void (*)(id, SEL, id, CFTimeInterval))o2)(self, p2, d, t);
        });

        SEL p3 = @selector(presentDrawable:atTime:);
        __block IMP o3 = NULL;
        o3 = Hook(cls, p3, ^(id self, id<MTLDrawable> d, CFTimeInterval t) {
            Apply(self, d);
            ((void (*)(id, SEL, id, CFTimeInterval))o3)(self, p3, d, t);
        });

        // the drawable must be readable
        SEL nd = @selector(nextDrawable);
        __block IMP oNd = NULL;
        oNd = Hook([CAMetalLayer class], nd, ^id(CAMetalLayer *self) {
            if (self.framebufferOnly) self.framebufferOnly = NO;
            id dr = ((id (*)(id, SEL))oNd)(self, nd);
            if (dr) {
                static dispatch_once_t once;
                dispatch_once(&once, ^{ HookDrawable(object_getClass(dr)); });
                objc_setAssociatedObject(dr, &kDone, nil, OBJC_ASSOCIATION_RETAIN);
            }
            return dr;
        });
        Log(@"libssr loaded");
        dispatch_async(dispatch_get_main_queue(), ^{ ShowStatus(); });
    }
}
