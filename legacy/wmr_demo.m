// wmr_demo.m — Démo VR "from scratch" du Lenovo Explorer sur macOS.
//
// - Affichage stéréo plein écran sur le panneau du casque (2880x1440@90, écran "MR")
// - Tracking de tête 3DOF depuis l'IMU (HoloLens Sensors 045e:0659, protocole Monado)
// - Correction de distorsion lentille (polynomial3K lu dans wmr_config.json)
//
// Compile:
//   clang -O2 -framework Foundation -framework AppKit -framework Metal -framework MetalKit \
//         -framework simd -I/opt/homebrew/include/hidapi \
//         wmr_demo.m -L/opt/homebrew/lib -lhidapi -o wmr_demo

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <simd/simd.h>
#import <hidapi.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
#include <unistd.h>

#define HOLO_VID 0x045e
#define HOLO_PID 0x0659
#define EYE_W 1440
#define EYE_H 1440
#define PANEL_W 2880
#define PANEL_H 1440

// ---------- état partagé IMU ----------
// quaternion stocké en float4 (x, y, z, w)
static simd_float4 g_head = {0, 0, 0, 1};
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static volatile int g_imu_ok = 0;

static simd_float4 quat_mul(simd_float4 a, simd_float4 b) {
    return simd_make_float4(
        a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
        a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
        a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
        a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z);
}
static simd_float4 quat_norm(simd_float4 q) {
    float l = sqrtf(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    return l > 0 ? q / l : simd_make_float4(0,0,0,1);
}

static simd_float4x4 mat4_cols(simd_float4 c0, simd_float4 c1, simd_float4 c2, simd_float4 c3) {
    return simd_transpose(simd_matrix_from_rows(c0, c1, c2, c3));
}
static simd_float3 quat_rotate(simd_float4 q, simd_float3 v) {
    simd_float4 qv = simd_make_float4(v.x, v.y, v.z, 0);
    simd_float4 qc = simd_make_float4(-q.x, -q.y, -q.z, q.w);
    simd_float4 r = quat_mul(quat_mul(q, qv), qc);
    return simd_make_float3(r.x, r.y, r.z);
}

static void imu_thread(void) {
    hid_device *h = hid_open(HOLO_VID, HOLO_PID, NULL);
    if (!h) { fprintf(stderr, "[demo] IMU non ouvert\n"); return; }
    uint8_t on[64] = {0x02, 0x07};
    if (hid_write(h, on, 64) <= 0) { fprintf(stderr, "[demo] IMU write KO\n"); hid_close(h); return; }
    hid_set_nonblocking(h, 1);
    fprintf(stderr, "[demo] IMU actif\n");
    uint64_t last_ts = 0;
    float gbias[3] = {0,0,0};
    while (1) {
        uint8_t buf[512];
        int n = hid_read_timeout(h, buf, sizeof(buf), 100);
        if (n < 345 || buf[0] != 0x01) continue;
        const uint8_t *p = buf + 1;
        p += 8;                       // températures
        uint64_t gts[4];
        for (int i = 0; i < 4; i++) { gts[i] = 0; for (int b = 0; b < 8; b++) gts[i] |= (uint64_t)p[i*8+b] << (8*b); }
        p += 32;
        int16_t gyro[3][32];
        for (int i = 0; i < 3; i++) for (int j = 0; j < 32; j++) { gyro[i][j] = (int16_t)(p[0] | (p[1]<<8)); p += 2; }
        uint64_t ats[4];
        for (int i = 0; i < 4; i++) { ats[i] = 0; for (int b = 0; b < 8; b++) ats[i] |= (uint64_t)p[i*8+b] << (8*b); }
        p += 32;
        int32_t accel[3][4];
        for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) { accel[i][j] = (int32_t)(p[0] | (p[1]<<8) | (p[2]<<16) | ((uint32_t)p[3]<<24)); p += 4; }

        // échantillon moyen du groupe (comme Monado: somme des 8 sous-échantillons * 0.001 * 0.125)
        float w[3], a[3];
        for (int ax = 0; ax < 3; ax++) {
            int s = 0; for (int j = 0; j < 8; j++) s += gyro[ax][8*3+j];
            w[ax] = s * 0.001f * 0.125f;
            a[ax] = accel[ax][3] * 0.001f;
        }
        double dt = 0;
        if (last_ts) dt = (gts[3] - last_ts) * 100e-9;
        last_ts = gts[3];
        if (dt <= 0 || dt > 0.1) dt = 0.004;

        // correction gravité (Mahony simplifié)
        float alen = sqrtf(a[0]*a[0]+a[1]*a[1]+a[2]*a[2]);
        if (alen > 1e-3f) {
            float an[3] = {a[0]/alen, a[1]/alen, a[2]/alen};
            // gravité prédite dans le repère monde avec la rotation courante
            pthread_mutex_lock(&g_lock);
            simd_float4 q = g_head;
            pthread_mutex_unlock(&g_lock);
            simd_float3 g_pred = quat_rotate(q, simd_make_float3(0,0,1));
            float ex = an[1]*g_pred.z - an[2]*g_pred.y;
            float ey = an[2]*g_pred.x - an[0]*g_pred.z;
            float ez = an[0]*g_pred.y - an[1]*g_pred.x;
            const float Kp = 0.5f;
            w[0] += Kp*ex; w[1] += Kp*ey; w[2] += Kp*ez;
        }
        // intégration quaternion: q += 0.5 * dt * (w ⊗ q)
        pthread_mutex_lock(&g_lock);
        simd_float4 q = g_head;
        simd_float4 wq = simd_make_float4(w[0], w[1], w[2], 0);
        simd_float4 dq = quat_mul(wq, q);
        q += 0.5f * (float)dt * dq;
        q = quat_norm(q);
        g_head = q;
        pthread_mutex_unlock(&g_lock);
        g_imu_ok++;
        if (g_imu_ok % 250 == 0)
            fprintf(stderr, "[demo] imu paquets=%d q=(%.3f %.3f %.3f %.3f)\n", g_imu_ok,
                    q.x, q.y, q.z, q.w);
    }
}

// ---------- shaders ----------
static const char *kSceneShaderSrc =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VIn { float3 pos [[attribute(0)]]; float3 normal [[attribute(1)]]; float3 color [[attribute(2)]]; };\n"
"struct VOut { float4 pos [[position]]; float3 normal; float3 color; };\n"
"struct U { float4x4 viewProj; float4x4 model; };\n"
"vertex VOut vmain(VIn in [[stage_in]], constant U &u [[buffer(0)]]) {\n"
"    VOut o;\n"
"    o.pos = u.viewProj * u.model * float4(in.pos, 1);\n"
"    o.normal = (u.model * float4(in.normal, 0)).xyz;\n"
"    o.color = in.color;\n"
"    return o;\n"
"}\n"
"fragment float4 fmain(VOut in [[stage_in]]) {\n"
"    float3 n = normalize(in.normal);\n"
"    float3 l = normalize(float3(0.5, 0.8, 0.6));\n"
"    float d = max(dot(n, l), 0.0) * 0.8 + 0.2;\n"
"    return float4(in.color * d, 1);\n"
"}\n";

static const char *kPostShaderSrc =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VOut { float4 pos [[position]]; float2 uv; };\n"
"vertex VOut vmain(uint vid [[vertex_id]]) {\n"
"    float2 p[3] = { {-1,-1}, {3,-1}, {-1,3} };\n"
"    VOut o; o.pos = float4(p[vid], 0, 1); o.uv = p[vid]*0.5 + 0.5; return o;\n"
"}\n"
"struct P { float2 center; float k1, k2, k3; };\n"
"fragment float4 fmain(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],\n"
"                     constant P &p [[buffer(0)]]) {\n"
"    sampler s(filter::linear, address::clamp_to_edge);\n"
"    float2 pix = in.uv * float2(1440.0, 1440.0);\n"
"    float2 d = pix - p.center;\n"
"    float r2 = dot(d, d);\n"
"    float f = 1.0 + p.k1*r2 + p.k2*r2*r2 + p.k3*r2*r2*r2;\n"
"    float2 src = p.center + d * f;\n"
"    return tex.sample(s, src / float2(1440.0, 1440.0));\n"
"}\n";

// ---------- renderer ----------
@interface Renderer : NSObject <MTKViewDelegate>
@end

struct Vtx { simd_float3 pos, normal, color; };

@implementation Renderer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _scenePSO;
    id<MTLRenderPipelineState> _postPSO;
    id<MTLBuffer> _vb;
    id<MTLTexture> _eyeTex[2];
    id<MTLTexture> _depthTex;
    id<MTLDepthStencilState> _depthState;
    float _angle;
}
- (instancetype)initWithView:(MTKView *)view {
    self = [super init];
    _device = view.device;
    _queue = [_device newCommandQueue];
    // cube coloré (24 sommets) + plan sol (grid 10x10 en triangles -> simplifié: 2 triangles par case, on fait un grand plan)
    struct Vtx v[36 + 6];
    simd_float3 c[6] = {
        simd_make_float3(1,0.2,0.2), simd_make_float3(0.2,1,0.2), simd_make_float3(0.2,0.4,1),
        simd_make_float3(1,0.8,0.1), simd_make_float3(0.9,0.2,0.9), simd_make_float3(0.1,0.9,0.9)
    };
    simd_float3 faces[6][4] = {
        {simd_make_float3(-1,-1, 1), simd_make_float3( 1,-1, 1), simd_make_float3( 1, 1, 1), simd_make_float3(-1, 1, 1)},
        {simd_make_float3(-1,-1,-1), simd_make_float3(-1, 1,-1), simd_make_float3(-1, 1, 1), simd_make_float3(-1,-1, 1)},
        {simd_make_float3( 1,-1,-1), simd_make_float3( 1,-1, 1), simd_make_float3( 1, 1, 1), simd_make_float3( 1, 1,-1)},
        {simd_make_float3(-1,-1,-1), simd_make_float3( 1,-1,-1), simd_make_float3( 1,-1, 1), simd_make_float3(-1,-1, 1)},
        {simd_make_float3(-1, 1,-1), simd_make_float3(-1, 1, 1), simd_make_float3( 1, 1, 1), simd_make_float3( 1, 1,-1)},
        {simd_make_float3(-1,-1,-1), simd_make_float3( 1,-1,-1), simd_make_float3(-1, 1,-1), simd_make_float3( 1, 1,-1)},
    };
    simd_float3 fn[6] = {
        simd_make_float3(0,0,1), simd_make_float3(0,0,-1), simd_make_float3(1,0,0),
        simd_make_float3(-1,0,0), simd_make_float3(0,1,0), simd_make_float3(0,-1,0)
    };
    for (int f = 0; f < 6; f++) {
        int idx[6] = {0,1,2, 0,2,3};
        for (int k = 0; k < 6; k++) {
            v[f*6+k].pos = faces[f][idx[k]] * 0.5f;
            v[f*6+k].normal = fn[f];
            v[f*6+k].color = c[f];
        }
    }
    // sol
    simd_float3 g[4] = {
        simd_make_float3(-5,-1.2,-5), simd_make_float3(5,-1.2,-5),
        simd_make_float3(5,-1.2,5), simd_make_float3(-5,-1.2,5)
    };
    int gi[6] = {0,1,2,0,2,3};
    for (int k = 0; k < 6; k++) {
        v[36+k].pos = g[gi[k]];
        v[36+k].normal = simd_make_float3(0,1,0);
        v[36+k].color = simd_make_float3(0.25,0.25,0.3);
    }
    _vb = [_device newBufferWithBytes:v length:sizeof(v) options:MTLResourceStorageModeShared];

    // PSO scène
    NSError *err = nil;
    id<MTLLibrary> lib = [_device newLibraryWithSource:[NSString stringWithUTF8String:kSceneShaderSrc] options:nil error:&err];
    if (!lib) { NSLog(@"scene lib: %@", err); return self; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vmain"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fmain"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor new];
    vd.attributes[0].format = MTLVertexFormatFloat3; vd.attributes[0].offset = 0;  vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatFloat3; vd.attributes[1].offset = 12; vd.attributes[1].bufferIndex = 0;
    vd.attributes[2].format = MTLVertexFormatFloat3; vd.attributes[2].offset = 24; vd.attributes[2].bufferIndex = 0;
    vd.layouts[0].stride = sizeof(struct Vtx);
    pd.vertexDescriptor = vd;
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionLess;
    dd.depthWriteEnabled = YES;
    _depthState = [_device newDepthStencilStateWithDescriptor:dd];
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    _scenePSO = [_device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!_scenePSO) NSLog(@"scene pso: %@", err);

    // PSO post
    id<MTLLibrary> lib2 = [_device newLibraryWithSource:[NSString stringWithUTF8String:kPostShaderSrc] options:nil error:&err];
    MTLRenderPipelineDescriptor *pd2 = [MTLRenderPipelineDescriptor new];
    pd2.vertexFunction = [lib2 newFunctionWithName:@"vmain"];
    pd2.fragmentFunction = [lib2 newFunctionWithName:@"fmain"];
    pd2.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    _postPSO = [_device newRenderPipelineStateWithDescriptor:pd2 error:&err];
    if (!_postPSO) NSLog(@"post pso: %@", err);

    // textures par œil + depth
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:EYE_W height:EYE_H mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    for (int i = 0; i < 2; i++) _eyeTex[i] = [_device newTextureWithDescriptor:td];
    MTLTextureDescriptor *ddd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
        width:EYE_W height:EYE_H mipmapped:NO];
    ddd.usage = MTLTextureUsageRenderTarget;
    ddd.storageMode = MTLStorageModePrivate;
    _depthTex = [_device newTextureWithDescriptor:ddd];
    return self;
}

- (void)drawInMTKView:(MTKView *)view {
    _angle += 0.008f;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable) return;
    pthread_mutex_lock(&g_lock);
    simd_float4 head = g_head;
    pthread_mutex_unlock(&g_lock);

    id<MTLCommandBuffer> cb = [_queue commandBuffer];

    // 1) rendu scène dans les 2 textures œil
    for (int eye = 0; eye < 2; eye++) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _eyeTex[eye];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.05, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = _depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:_scenePSO];
        [enc setDepthStencilState:_depthState];
        [enc setVertexBuffer:_vb offset:0 atIndex:0];
        [enc setViewport:(MTLViewport){0, 0, EYE_W, EYE_H, 0, 1}];

        float ipd = 0.0624f;
        simd_float3 eyePos = eye == 0 ? simd_make_float3(-ipd/2, 0, 0) : simd_make_float3(ipd/2, 0, 0);
        // caméra: position monde = eyePos, orientation = head (world = R_head * local)
        simd_float3 c0 = quat_rotate(head, simd_make_float3(1,0,0));
        simd_float3 c1 = quat_rotate(head, simd_make_float3(0,1,0));
        simd_float3 c2 = quat_rotate(head, simd_make_float3(0,0,1));
        // view = R_head^T * T(-eyePos)
        simd_float4x4 view = mat4_cols(
            simd_make_float4(c0.x, c1.x, c2.x, 0),
            simd_make_float4(c0.y, c1.y, c2.y, 0),
            simd_make_float4(c0.z, c1.z, c2.z, 0),
            simd_make_float4(-simd_dot(c0, eyePos), -simd_dot(c1, eyePos), -simd_dot(c2, eyePos), 1));
        float fov = 100.0f * (float)M_PI / 180.0f;
        float fn = 0.05f, ff = 100.0f, tf = 1.0f / tanf(fov / 2.0f);
        simd_float4x4 proj = mat4_cols(
            simd_make_float4(tf, 0, 0, 0),
            simd_make_float4(0, tf, 0, 0),
            simd_make_float4(0, 0, ff/(fn-ff), -1),
            simd_make_float4(0, 0, ff*fn/(fn-ff), 0));
        // rotation lente de la scène + translation (Rodrigues autour de Y, puis translate)
        float ca = cosf(_angle), sa = sinf(_angle);
        simd_float4x4 rotY = mat4_cols(
            simd_make_float4(ca, 0, -sa, 0),
            simd_make_float4(0, 1, 0, 0),
            simd_make_float4(sa, 0, ca, 0),
            simd_make_float4(0, 0, 0, 1));
        simd_float4x4 tr = mat4_cols(
            simd_make_float4(1, 0, 0, 0),
            simd_make_float4(0, 1, 0, 0),
            simd_make_float4(0, 0, 1, 0),
            simd_make_float4(0, 0.2f, -3.0f, 1));
        simd_float4x4 model = simd_mul(tr, rotY);
        struct { simd_float4x4 viewProj; simd_float4x4 model; } u;
        u.viewProj = simd_mul(proj, view);
        u.model = model;
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:42];
        [enc endEncoding];
    }

    // 2) post-traitement distorsion vers le panneau 2880x1440
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:_postPSO];
    // paramètres de distorsion lus de wmr_config.json (voie verte), centre par œil
    float cx = 717.78f, cy = 713.92f, k1 = 5.202e-07f, k2 = -1.146e-13f, k3 = 1.691e-18f;
    for (int eye = 0; eye < 2; eye++) {
        struct { simd_float2 center; float k1, k2, k3; } p;
        p.center = eye == 0 ? simd_make_float2(cx, cy) : simd_make_float2(PANEL_W - cx, cy);
        p.k1 = k1; p.k2 = k2; p.k3 = k3;
        [enc setViewport:(MTLViewport){eye * EYE_W, 0, EYE_W, EYE_H, 0, 1}];
        [enc setFragmentTexture:_eyeTex[eye] atIndex:0];
        [enc setFragmentBytes:&p length:sizeof(p) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
}
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    NSApplication *app = NSApp;
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens)
        if ([s.localizedName containsString:@"MR"]) screen = s;
    NSLog(@"[demo] écran: %@ %@", screen.localizedName, NSStringFromRect(screen.frame));

    NSRect frame = screen.frame;
    _window = [[NSWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless
        backing:NSBackingStoreBuffered defer:NO screen:screen];
    [_window setLevel:NSMainMenuWindowLevel + 1];
    [_window setBackgroundColor:NSColor.blackColor];
    [_window setOpaque:YES];

    MTKView *view = [[MTKView alloc] initWithFrame:frame];
    view.device = MTLCreateSystemDefaultDevice();
    view.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    view.drawableSize = CGSizeMake(PANEL_W, PANEL_H);
    view.preferredFramesPerSecond = 90;
    view.framebufferOnly = YES;
    view.delegate = [[Renderer alloc] initWithView:view];
    [_window setContentView:view];
    [_window makeKeyAndOrderFront:nil];
    [app activateIgnoringOtherApps:YES];
    [NSCursor hide];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }
@end

int main(int argc, char **argv) {
    hid_init();
    pthread_t th;
    pthread_create(&th, NULL, (void *(*)(void *))imu_thread, NULL);
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
