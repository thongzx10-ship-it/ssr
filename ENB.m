// libenb.dylib - colour / sharpen / bloom pass with the values of the user's ENB preset
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

static NSString *const kShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
// ---- values from the preset's ini files: edit here ----
"constant float3 IN_BLACK=float3(0.0314,0.0353,0.0392);\n"  // enbeffect.fx.ini
"constant float3 IN_WHITE=float3(0.9568,0.9353,0.9137);\n"
"constant float VIGNETTE=0.2996,VIG_IN=0.2,VIG_OUT=2.0;\n"
"constant float SHARPEN=1.8;\n"                              // enbeffectpostpass.fx.ini (day)
"constant float GRAIN=0.0021;\n"
"constant float BLOOM=0.067;\n"                              // enbbloom.fx.ini
// -------------------------------------------------------
"struct V{float4 p[[position]];float2 uv;};\n"
"vertex V vs(uint i[[vertex_id]]){float2 u=float2((i<<1)&2,i&2);return{float4(u*float2(2,-2)+float2(-1,1),0,1),u};}\n"
"constexpr sampler sl(filter::linear,address::clamp_to_edge);\n"
"fragment float4 fs(V in[[stage_in]],texture2d<float> C[[texture(0)]],constant float&time[[buffer(0)]]){\n"
"float2 uv=in.uv,px=1.0/float2(C.get_width(),C.get_height());\n"
"float4 base=C.sample(sl,uv);\n"
"float3 c=base.rgb;\n"
"float3 avg=(C.sample(sl,uv+float2(px.x,0.0)).rgb+C.sample(sl,uv-float2(px.x,0.0)).rgb\n"
"  +C.sample(sl,uv+float2(0.0,px.y)).rgb+C.sample(sl,uv-float2(0.0,px.y)).rgb)*0.25;\n"
"c+=clamp((c-avg)*SHARPEN*0.35,float3(-0.08),float3(0.08));\n"
"float3 glow=float3(0.0),lum=float3(0.2126,0.7152,0.0722);\n"
"for(int i=0;i<10;i++){\n"
"  float r=sqrt((float(i)+0.5)/10.0)*0.03,g=float(i)*2.39996;\n"
"  float3 s=C.sample(sl,uv+float2(cos(g)*px.x/px.y,sin(g))*r).rgb;\n"
"  glow+=s*saturate((dot(s,lum)-0.7)*3.0);\n"
"}\n"
"c+=glow*0.1*(BLOOM*4.0)*(1.0-saturate(c));\n"
"c=saturate((c-IN_BLACK)/(IN_WHITE-IN_BLACK));\n"
"c*=1.0-VIGNETTE*smoothstep(VIG_IN,VIG_OUT,length((uv-0.5)*2.0));\n"
"float n=fract(sin(dot(uv/px+fract(time)*91.7,float2(12.9898,78.233)))*43758.5453);\n"
"c+=(n-0.5)*GRAIN*2.0;\n"
"return float4(saturate(c),base.a);\n"
"}\n";

static id<MTLRenderPipelineState> gPSO;
static id<MTLTexture> gCopy;

static void Log(NSString *s) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/enb.log"];
    FILE *f = fopen(p.UTF8String, "a");
    if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
}

static void Apply(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable) {
    if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
    id<MTLTexture> target = ((id<CAMetalDrawable>)drawable).texture;
    if (target.framebufferOnly) return;
    id<MTLDevice> dev = cb.device;
    if (!gPSO) {
        static BOOL failed;
        if (failed) return;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [lib newFunctionWithName:@"vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"fs"];
        p.colorAttachments[0].pixelFormat = target.pixelFormat;
        if (lib) gPSO = [dev newRenderPipelineStateWithDescriptor:p error:&err];
        if (!gPSO) { failed = YES; Log([NSString stringWithFormat:@"shader error: %@", err]); return; }
        Log(@"enb running");
    }
    if (!gCopy || gCopy.width != target.width || gCopy.height != target.height || gCopy.pixelFormat != target.pixelFormat) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
            width:target.width height:target.height mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModePrivate;
        gCopy = [dev newTextureWithDescriptor:d];
    }
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(target.width, target.height, 1)
             toTexture:gCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [b endEncoding];

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    float time = (float)fmod(CACurrentMediaTime(), 100.0);
    [e setRenderPipelineState:gPSO];
    [e setFragmentTexture:gCopy atIndex:0];
    [e setFragmentBytes:&time length:sizeof(time) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static IMP Hook(Class c, SEL s, id block) {
    Method m = class_getInstanceMethod(c, s);
    return m ? method_setImplementation(m, imp_implementationWithBlock(block)) : NULL;
}

__attribute__((constructor)) static void Init(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        Class cls = object_getClass([[dev newCommandQueue] commandBuffer]);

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
        SEL nd = @selector(nextDrawable);
        __block IMP oNd = NULL;
        oNd = Hook([CAMetalLayer class], nd, ^id(CAMetalLayer *self) {
            if (self.framebufferOnly) self.framebufferOnly = NO;
            return ((id (*)(id, SEL))oNd)(self, nd);
        });
        Log(@"libenb loaded");
    }
}
