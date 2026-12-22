// libssr.dylib - screen-space reflections, on wet roads, plus raindrops on the screen and ENB-style colour, bloom and sharpening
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
static float gWet, gDrops;
typedef struct { float wet, rain, time, car; float v[10][4]; } Uniforms; // v: cam,rt,up,fw,org,ax,ay,az,mn,mx
static Uniforms gCar;

static void Log(NSString *s) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ssr.log"];
    FILE *f = fopen(p.UTF8String, "a");
    if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
}

// ---- weather, read through the ScriptHookV that ships with the game ----
static void (*pInit)(uint64_t);
static uint64_t *(*pCall)(void);
static void (*pWait)(uint32_t);
static void (*pPush)(uint64_t);

static void PushF(float f) { uint64_t v = 0; memcpy(&v, &f, 4); pPush(v); }
static void CallV(float *o) { uint64_t *r = pCall(); for (int i = 0; i < 3; i++) o[i] = *(float *)&r[i]; }

static void Offset(int ent, float x, float y, float z, float *o) {
    pInit(0x1899F328B0E12848ULL); // GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS
    pPush((uint64_t)ent); PushF(x); PushF(y); PushF(z);
    CallV(o);
}

static void ReadCar(void) {
    Uniforms c = {0};
    pInit(0xD80958FC74E988A6ULL); // PLAYER_PED_ID
    int ped = *(int *)pCall();
    pInit(0x9A9112A0FE9A4713ULL); // GET_VEHICLE_PED_IS_IN
    pPush((uint64_t)ped); pPush(0);
    int veh = *(int *)pCall();
    if (veh) {
        float *cam = c.v[0], *rt = c.v[1], *up = c.v[2], *fw = c.v[3], *org = c.v[4];
        float rot[3], px[3], py[3], pz[3];
        pInit(0xA200EB1EE790F448ULL); CallV(cam); // final camera position
        pInit(0x5B4E4C817FCC2DFBULL); pPush(2); CallV(rot); // rotation
        pInit(0x80EC114669DAEFF4ULL); float fov = *(float *)pCall();
        pInit(0xD0082607100D7193ULL); cam[3] = *(float *)pCall(); // near clip
        float k = (float)M_PI / 180.0f, pi = rot[0] * k, yaw = rot[2] * k;
        rt[0] = cosf(yaw); rt[1] = sinf(yaw); rt[2] = 0; rt[3] = tanf(fov * k * 0.5f);
        fw[0] = -sinf(yaw) * cosf(pi); fw[1] = cosf(yaw) * cosf(pi); fw[2] = sinf(pi);
        up[0] = rt[1] * fw[2] - rt[2] * fw[1];
        up[1] = rt[2] * fw[0] - rt[0] * fw[2];
        up[2] = rt[0] * fw[1] - rt[1] * fw[0];
        Offset(veh, 0, 0, 0, org); Offset(veh, 1, 0, 0, px); Offset(veh, 0, 1, 0, py); Offset(veh, 0, 0, 1, pz);
        for (int i = 0; i < 3; i++) { c.v[5][i] = px[i] - org[i]; c.v[6][i] = py[i] - org[i]; c.v[7][i] = pz[i] - org[i]; }
        pInit(0x9F47B058362C84B5ULL); pPush((uint64_t)veh); // GET_ENTITY_MODEL
        uint32_t model = *(uint32_t *)pCall();
        float mn[6] = {0}, mx[6] = {0}; // script vectors use 8 bytes per component
        pInit(0x03E8D3D5F549087AULL); pPush(model); pPush((uint64_t)mn); pPush((uint64_t)mx); pCall();
        for (int i = 0; i < 3; i++) { c.v[8][i] = mn[i * 2]; c.v[9][i] = mx[i * 2]; }
        c.car = cam[3] > 0 ? 1 : 0;
    }
    if (!veh) {
        pInit(0x2107BA504071A6BBULL); pPush((uint64_t)ped); // GET_INTERIOR_FROM_ENTITY
        if (*(int *)pCall()) c.car = -1;
    }
    @synchronized (gLock) { gCar = c; }
}

static void WeatherScript(void) {
    for (;;) {
        pInit(0x96695E368AD855F3ULL); // GET_RAIN_LEVEL, 0..1
        uint64_t *r = pCall();
        if (r) { gRain = *(float *)r; gHasWeather = 1; }
        ReadCar();
        pWait(0); // every frame, so drops stay on the car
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
    pPush = dlsym(h, "nativePush64");
    if (!reg || !pInit || !pCall || !pWait || !pPush) return NO;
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
"static float4 SSR(float2 uv,texture2d<float> C,depth2d<float> D,float wet){\n"
"\n"
"float4 base=C.sample(sl,uv);\n"
"float d=D.sample(sn,uv);\n"
"if(wet<0.01||d<=1e-5||uv.y<0.4)return base;\n"
"float a=float(C.get_width())/C.get_height();\n"
"float3 p=VP(D,uv,a);\n"
"float3 n=NR(D,uv,p,a,2.0);\n"
"if(n.y<0.85)return base;\n"
"float3 w=NR(D,uv,p,a,16.0);\n"
"if(dot(n,w)<0.96)return base;\n"
"float3 N=normalize(n+w*2.0),v=normalize(p),R=reflect(v,N),q=p;\n"
"float s=p.z*0.03;\n"
"for(int i=0;i<32;i++){\n"
"float3 o=q;q+=R*s;s*=1.09;\n"
"if(q.z<=0.0)break;\n"
"float2 u=PR(q,a);\n"
"if(any(u<float2(0.0))||any(u>float2(1.0)))break;\n"
"float sd=D.sample(sn,u);\n"
"if(sd<=1e-5||q.z<1.0/sd+p.z*0.002)continue;\n"
"float3 lo=o,hi=q;\n"
"for(int j=0;j<4;j++){float3 m=(lo+hi)*0.5;float md=D.sample(sn,PR(m,a));if(md>1e-5&&m.z>1.0/md)hi=m;else lo=m;}\n"
"float2 h=PR(hi,a);\n"
"float hd=D.sample(sn,h);\n"
"if(hd<=1e-5||hi.z-1.0/hd>s*0.15+p.z*0.01)continue;\n"
"float r=1.0+6.0*saturate(length(hi-p)/(p.z*4.0));\n"
"float2 x=float2(r/C.get_width(),0.0),y=float2(0.0,r/C.get_height());\n"
"float3 c=C.sample(sl,h).rgb;\n"
"float2 e=smoothstep(float2(0.0),float2(0.12),h)*smoothstep(float2(0.0),float2(0.12),1.0-h);\n"
"float f=pow(1.0-saturate(dot(-v,N)),3.0);\n"
"float k=wet*e.x*e.y*(0.08+0.5*f)*smoothstep(0.4,0.5,uv.y);\n"
"return float4(mix(base.rgb,c,k),base.a);}\n"
"return base;}\n"
"struct U{float wet,rain,time,car;float4 cam,rt,up,fw,org,ax,ay,az,mn,mx;};\n"
"static float2 H(float2 p){p=float2(dot(p,float2(127.1,311.7)),dot(p,float2(269.5,183.3)));return fract(sin(p)*43758.5453);}\n"
"static float3 DR(float2 p,float cells,float t,float slide,float amount){\n"
"float2 g=p*cells;g.y-=t*slide;\n"
"float2 id=floor(g),f=fract(g)-0.5,h=H(id);\n"
"if(H(id+7.3).x>amount)return float3(0.0);\n"
"float r=0.12+0.16*H(id+3.1).y;\n"
"float2 d=f-(h-0.5)*0.5;d.y*=0.85;\n"
"float life=fract(t*(0.15+h.x*0.25)+h.y);\n"
"float m=(1.0-smoothstep(r*0.6,r,length(d)))*(1.0-smoothstep(0.6,1.0,life));\n"
"return float3(d/r*m,m);}\n"
"constant float BLOOM=0.35;\n"
"constant float SHARPEN=0.35;\n"
"constant float CONTRAST=1.06;\n"
"constant float SATURATION=1.10;\n"
"constant float VIGNETTE=0.18;\n"
"static float3 ENB(float3 c,float2 uv,texture2d<float> C){\n"
"float2 px=1.0/float2(C.get_width(),C.get_height());\n"
"float3 base=C.sample(sl,uv).rgb;\n"
"float3 avg=(C.sample(sl,uv+float2(px.x,0.0)).rgb+C.sample(sl,uv-float2(px.x,0.0)).rgb+C.sample(sl,uv+float2(0.0,px.y)).rgb+C.sample(sl,uv-float2(0.0,px.y)).rgb)*0.25;\n"
"c+=clamp(base-avg,float3(-0.1),float3(0.1))*SHARPEN;\n"
"float3 lum=float3(0.2126,0.7152,0.0722),b=float3(0.0);\n"
"for(int i=0;i<8;i++){\n"
"float r=sqrt((float(i)+0.5)/8.0)*0.025,g=float(i)*2.39996;\n"
"float3 s=C.sample(sl,uv+float2(cos(g)*px.x/px.y,sin(g))*r).rgb;\n"
"b+=s*saturate((dot(s,lum)-0.72)*3.0);}\n"
"c+=b/8.0*BLOOM*(1.0-saturate(c));\n"
"float l=dot(c,lum);\n"
"c=mix(float3(l),c,float3(SATURATION));\n"
"c=(c-0.5)*CONTRAST+0.5;\n"
"c*=mix(float3(0.97,0.99,1.03),float3(1.04,1.01,0.96),float3(saturate(l)));\n"
"float2 d=uv-0.5;\n"
"c*=1.0-VIGNETTE*saturate(dot(d,d)*2.0);\n"
"return saturate(c);}\n"
"// pixel position in the vehicle's own space, from depth and the game camera\n"
"static float3 LP(float2 uv,depth2d<float> D,float a,constant U&u){\n"
"float z=u.cam.w/max(float(D.sample(sn,uv)),1e-6);\n"
"float3 w=u.cam.xyz+u.rt.xyz*((uv.x*2.0-1.0)*a*u.rt.w*z)+u.up.xyz*((1.0-uv.y*2.0)*u.rt.w*z)+u.fw.xyz*z-u.org.xyz;\n"
"return float3(dot(w,u.ax.xyz),dot(w,u.ay.xyz),dot(w,u.az.xyz));}\n"
"static float3 CAR(float2 uv,depth2d<float> D,float a,constant U&u){\n"
"if(D.sample(sn,uv)<=1e-5)return float3(0.0);\n"
"float3 l=LP(uv,D,a,u);\n"
"if(any(l<u.mn.xyz-0.05)||any(l>u.mx.xyz+0.05)||l.z<u.mn.z+0.18)return float3(0.0);\n"
"float2 t=1.0/float2(D.get_width(),D.get_height());\n"
"float3 n=abs(normalize(cross(LP(uv+float2(t.x,0.0),D,a,u)-l,LP(uv+float2(0.0,t.y),D,a,u)-l)));\n"
"float amt=0.45*u.wet;\n"
"if(n.z>n.x&&n.z>n.y)return DR(l.xy,45.0,u.time,0.0,amt);\n"
"if(n.x>n.y)return DR(float2(l.y,-l.z),45.0,u.time,0.7,amt);\n"
"return DR(float2(l.x,-l.z),45.0,u.time,0.7,amt);}\n"
"static float3 RP(float2 g,float t){\n"
"float2 id=floor(g),f=fract(g)-0.5;\n"
"id-=256.0*floor(id/256.0);\n"
"float2 h=H(id);\n"
"float c=t*1.7+h.x,age=fract(c);\n"
"if(H(id+floor(c)).y>0.65)return float3(0.0);\n"
"float2 d=f-(h-0.5)*0.4;\n"
"float l=length(d),ring=(1.0-smoothstep(0.0,0.07,abs(l-age*0.32)))*(1.0-age);\n"
"return float3(d/max(l,1e-4)*ring,ring);}\n"
"static float3 DL(float2 p,float cells,float t,float amount){\n"
"float2 g=p*cells,id=floor(g),f=fract(g)-0.5,h=H(id);\n"
"if(H(id+7.3).x>amount)return float3(0.0);\n"
"float2 d=f-(h-0.5)*0.55;\n"
"float k=H(id+3.1).y;\n"
"float r=(0.07+0.19*k*k)*(1.0+0.3*sin(atan2(d.y,d.x)*3.0+h.x*6.28));\n"
"float life=fract(t*(0.08+h.x*0.12)+h.y);\n"
"float m=(1.0-smoothstep(r*0.65,r,length(d)))*(1.0-smoothstep(0.7,1.0,life));\n"
"return float3(d/r*m,m);}\n"
"fragment float4 fs(V in[[stage_in]],texture2d<float> C[[texture(0)]],depth2d<float> D[[texture(1)]],constant U&u[[buffer(0)]]){\n"
"float a=float(C.get_width())/C.get_height();\n"
"float2 p=float2(in.uv.x*a,in.uv.y);\n"
"float3 n=float3(0.0);\n"
"if(u.rain>0.1&&abs(u.car)<0.5){\n"
"n=DL(p,18.0,u.time,0.14*u.rain);\n"
"if(n.z<=0.0)n=DL(p+3.7,34.0,u.time,0.24*u.rain);\n"
"if(n.z<=0.0)n=DL(p+9.1,70.0,u.time*1.3,0.2*u.rain);}\n"
"float3 cd=float3(0.0);\n"
"if(u.car>0.5&&n.z<=0.0&&u.wet>0.01)cd=CAR(in.uv,D,a,u);\n"
"float2 uv=in.uv-float2(n.x/a,n.y)*0.009-float2(cd.x/a,cd.y)*0.004;\n"
"if(cd.z>0.0)n=cd;\n"
"float3 rp=float3(0.0);\n"
"float d=D.sample(sn,in.uv);\n"
"if(u.rain>0.1&&u.car>-0.5&&in.uv.y>0.4&&d>1e-5){\n"
"float3 q=VP(D,in.uv,a);\n"
"if(NR(D,in.uv,q,a,4.0).y>0.85){\n"
"float nr=u.car>0.5?u.cam.w:0.2,z=nr/d;\n"
"float2 g=q.xz*nr;\n"
"if(u.car>0.5)g=(u.cam.xyz+u.rt.xyz*((in.uv.x*2.0-1.0)*a*u.rt.w*z)+u.up.xyz*((1.0-in.uv.y*2.0)*u.rt.w*z)+u.fw.xyz*z).xy;\n"
"rp=RP(g/0.22,u.time)*u.rain*(1.0-smoothstep(8.0,22.0,z));}}\n"
"uv-=float2(rp.x/a,rp.y)*0.006;\n"
"float4 col=SSR(uv,C,D,u.car<-0.5?0.0:u.wet);\n"
"float light=saturate(-n.x-n.y)*n.z*0.32+rp.z*0.14;\n"
"float rim=saturate(length(n.xy)-0.55)*n.z*0.45;\n"
"return float4(ENB(col.rgb,uv,C)*(1.0-rim)+light,col.a);}\n";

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
    gDrops += (fminf(gRain * 2.0f, 1.0f) - gDrops) * 0.05f; // screen drops: only while raining
    Uniforms u;
    @synchronized (gLock) { u = gCar; }
    u.wet = gWet; u.rain = gDrops; u.time = (float)fmod(now, 1000.0);
    if (!depth || target.framebufferOnly) return;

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
    [e setFragmentBytes:&u length:sizeof(u) atIndex:0];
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
