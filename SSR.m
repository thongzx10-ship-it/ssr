// libssr.dylib - screen-space reflections, while the road is wet
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static id<MTLTexture> gDepth, gDepthCopy, gColorCopy;
static id<MTLRenderPipelineState> gPSO;
static id<MTLCommandQueue> gQueue;
static NSObject *gLock;
static char kDone;
static volatile float gRain;
static volatile int gHasWeather;
static float gWet;

static void Log(NSString *s) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ssr.log"];
    FILE *f = fopen(p.UTF8String, "a");
    if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
}

// ---- weather, read through the ScriptHookV that ships with the game ----
static void (*pInit)(uint64_t);
static uint64_t *(*pCall)(void);
static void (*pWait)(uint32_t);

static void WeatherScript(void) {
    for (;;) {
        pInit(0x96695E368AD855F3ULL); // GET_RAIN_LEVEL, 0..1
        uint64_t *r = pCall();
        if (r) { gRain = *(float *)r; gHasWeather = 1; }
        pWait(250);
    }
}

static BOOL ConnectWeather(void) {
    NSString *path = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"ScriptHookV.dylib"];
    void *h = dlopen(path.UTF8String, RTLD_NOW | RTLD_NOLOAD);
    if (!h) return NO;
    void (*reg)(void *, void (*)(void)) = dlsym(h, "scriptRegister");
    pInit = dlsym(h, "nativeInit");
    pCall = dlsym(h, "nativeCall");
    pWait = dlsym(h, "scriptWait");
    if (!reg || !pInit || !pCall || !pWait) return NO;
    Dl_info info;
    dladdr((const void *)WeatherScript, &info);
    reg(info.dli_fbase, WeatherScript);
    Log(@"weather script registered");
    return YES;
}

// a warning is shown only if the weather still cannot be read after 2 minutes
static void Watch(void) {
    static CATextLayer *text;
    static BOOL connected;
    static int seconds;
    [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) {
        if (!connected) connected = ConnectWeather();
        if (gHasWeather) { [text removeFromSuperlayer]; [t invalidate]; return; }
        if ((seconds += 2) < 120 || text) return;
        id app = [NSClassFromString(@"UIApplication") valueForKey:@"sharedApplication"];
        CALayer *root = [[[app valueForKey:@"windows"] lastObject] valueForKey:@"layer"];
        if (!root) return;
        text = [CATextLayer layer];
        text.frame = CGRectMake(60, 24, 500, 20);
        text.fontSize = 12;
        text.contentsScale = 3;
        text.zPosition = 10000;
        text.string = connected ? @"SSR: script thoi tiet chua chay" : @"SSR: khong thay ScriptHookV";
        [root addSublayer:text];
    }];
}

static NSString *const kShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V{float4 p[[position]];float2 uv;};\n"
"vertex V vs(uint i[[vertex_id]]){float2 u=float2((i<<1)&2,i&2);return{float4(u*float2(2,-2)+float2(-1,1),0,1),u};}\n"
"constexpr sampler sl(filter::linear,address::clamp_to_edge);\n"
"constexpr sampler sn(filter::nearest,address::clamp_to_edge);\n"
"constant float T=0.466;\n"
"static float3 VP(depth2d<float> D,float2 u,float a){float z=1.0/max(float(D.sample(sn,u)),1e-6);return float3((u.x*2.0-1.0)*a*T*z,(1.0-u.y*2.0)*T*z,z);}\n"
"static float2 PR(float3 q,float a){return float2(q.x/(q.z*a*T),-q.y/(q.z*T))*0.5+0.5;}\n"
"static float3 NR(depth2d<float> D,float2 u,float3 p,float a,float r){\n"
"float2 x=float2(r/D.get_width(),0.0),y=float2(0.0,r/D.get_height());\n"
"float3 l=p-VP(D,u-x,a),g=VP(D,u+x,a)-p,t=p-VP(D,u-y,a),b=VP(D,u+y,a)-p;\n"
"float3 n=normalize(cross(abs(l.z)<abs(g.z)?l:g,abs(t.z)<abs(b.z)?t:b));\n"
"return dot(n,p)>0.0?-n:n;}\n"
"fragment float4 fs(V in[[stage_in]],texture2d<float> C[[texture(0)]],depth2d<float> D[[texture(1)]],constant float&wet[[buffer(0)]]){\n"
"float4 base=C.sample(sl,in.uv);\n"
"float d=D.sample(sn,in.uv);\n"
"if(d<=1e-5||in.uv.y<0.4)return base;\n"
"float a=float(C.get_width())/C.get_height();\n"
"float3 p=VP(D,in.uv,a);\n"
"float3 n=NR(D,in.uv,p,a,2.0);\n"
"if(n.y<0.85)return base;\n"
"float3 w=NR(D,in.uv,p,a,16.0);\n"
"if(dot(n,w)<0.96)return base;\n"
"float3 N=normalize(n+w*2.0),v=normalize(p),R=reflect(v,N),q=p;\n"
"float s=p.z*0.015;\n"
"for(int i=0;i<64;i++){\n"
"float3 o=q;q+=R*s;s*=1.055;\n"
"if(q.z<=0.0)break;\n"
"float2 u=PR(q,a);\n"
"if(any(u<float2(0.0))||any(u>float2(1.0)))break;\n"
"float sd=D.sample(sn,u);\n"
"if(sd<=1e-5||q.z<1.0/sd+p.z*0.002)continue;\n"
"float3 lo=o,hi=q;\n"
"for(int j=0;j<6;j++){float3 m=(lo+hi)*0.5;float md=D.sample(sn,PR(m,a));if(md>1e-5&&m.z>1.0/md)hi=m;else lo=m;}\n"
"float2 h=PR(hi,a);\n"
"float hd=D.sample(sn,h);\n"
"if(hd<=1e-5||hi.z-1.0/hd>s*0.15+p.z*0.01)continue;\n"
"float r=1.0+6.0*saturate(length(hi-p)/(p.z*4.0));\n"
"float2 x=float2(r/C.get_width(),0.0),y=float2(0.0,r/C.get_height());\n"
"float3 c=(C.sample(sl,h).rgb*2.0+C.sample(sl,h+x).rgb+C.sample(sl,h-x).rgb+C.sample(sl,h+y).rgb+C.sample(sl,h-y).rgb)/6.0;\n"
"float2 e=smoothstep(float2(0.0),float2(0.12),h)*smoothstep(float2(0.0),float2(0.12),1.0-h);\n"
"float f=pow(1.0-saturate(dot(-v,N)),3.0);\n"
"float k=wet*e.x*e.y*(0.08+0.5*f)*smoothstep(0.4,0.5,in.uv.y);\n"
"return float4(mix(base.rgb,c,k),base.a);}\n"
"return base;}\n";

static id<MTLTexture> Clone(id<MTLDevice> dev, id<MTLTexture> src, id<MTLTexture> old) {
    if (old && old.width == src.width && old.height == src.height && old.pixelFormat == src.pixelFormat) return old;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
        width:src.width height:src.height mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

static void Copy(id<MTLBlitCommandEncoder> b, id<MTLTexture> from, id<MTLTexture> to) {
    [b copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(from.width, from.height, 1)
             toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
}

static void Apply(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable) {
    if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
    id<MTLTexture> target = ((id<CAMetalDrawable>)drawable).texture;
    id<MTLTexture> depth;
    objc_setAssociatedObject(drawable, &kDone, @YES, OBJC_ASSOCIATION_RETAIN);
    @synchronized (gLock) { depth = gDepth; gDepth = nil; }

    float goal = fminf(gRain * 3.0f, 1.0f);
    // road wetness: soaks in about 10 s of rain, takes about 2 minutes to dry
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    float dt = last ? fminf((float)(now - last), 0.5f) : 0;
    last = now;
    if (goal > gWet) gWet = fminf(goal, gWet + dt / 10.0f);
    else gWet = fmaxf(goal, gWet - dt / 120.0f);
    float wet = gWet;
    if (wet < 0.01f || !depth || target.framebufferOnly) return; // dry: do nothing

    id<MTLDevice> dev = cb.device;
    if (!gPSO) {
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [lib newFunctionWithName:@"vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"fs"];
        p.colorAttachments[0].pixelFormat = target.pixelFormat;
        if (lib) gPSO = [dev newRenderPipelineStateWithDescriptor:p error:&err];
        if (!gPSO) {
            static dispatch_once_t once;
            dispatch_once(&once, ^{ Log([NSString stringWithFormat:@"shader error: %@", err]); });
            return;
        }
    }
    gColorCopy = Clone(dev, target, gColorCopy);
    gDepthCopy = Clone(dev, depth, gDepthCopy);
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    Copy(b, target, gColorCopy);
    Copy(b, depth, gDepthCopy);
    [b endEncoding];

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:gPSO];
    [e setFragmentTexture:gColorCopy atIndex:0];
    [e setFragmentTexture:gDepthCopy atIndex:1];
    [e setFragmentBytes:&wet length:sizeof(wet) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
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
            if (t && t.textureType == MTLTextureType2D && t.width >= 640 && t.width * 2 > t.height * 3 &&
                (t.pixelFormat == MTLPixelFormatDepth32Float || t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) &&
                t.storageMode != MTLStorageModeMemoryless) {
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
        dispatch_async(dispatch_get_main_queue(), ^{ Watch(); });
    }
}
