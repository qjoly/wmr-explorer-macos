// wmr_demo6dof.m — 6DOF VR demo of the Lenovo Explorer via the mini wmr_rt runtime.
// Full-screen stereo render on the headset panel ("MR" display 2880x1440@90),
// head pose = wmr_rt (stereo VO 6DOF, IMU 3DOF fallback), polynomial3K lens distortion.
//
// Build: see Makefile (target build/wmr_demo6dof)

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <simd/simd.h>
#include "wmr_rt.h"
#include <stdio.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define EYE_W 1440
#define EYE_H 1440
#define PANEL_W 2880
#define PANEL_H 1440

static const char *kSceneShaderSrc =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VIn { float3 pos [[attribute(0)]]; float3 normal [[attribute(1)]]; float3 color [[attribute(2)]]; };\n"
"struct VOut { float4 pos [[position]]; float3 normal; float3 color; };\n"
"struct U { float4x4 viewProj; float4x4 model; };\n"
"vertex VOut vmain(VIn in [[stage_in]], constant U &u [[buffer(0)]]) {\n"
"    VOut o; o.pos = u.viewProj * u.model * float4(in.pos, 1);\n"
"    o.normal = (u.model * float4(in.normal, 0)).xyz; o.color = in.color; return o;\n"
"}\n"
"fragment float4 fmain(VOut in [[stage_in]]) {\n"
"    float3 n = normalize(in.normal);\n"
"    float3 l = normalize(float3(0.5, 0.8, 0.6));\n"
"    float d = max(dot(n, l), 0.0) * 0.75 + 0.25;\n"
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

struct Vtx { simd_float3 pos, normal, color; };

static simd_float4x4 mat4_cols(simd_float4 c0, simd_float4 c1, simd_float4 c2, simd_float4 c3) {
    return simd_transpose(simd_matrix_from_rows(c0, c1, c2, c3));
}
static simd_float3 quat_rotate(simd_float4 q, simd_float3 v) {
    // q * (v,0) * q^-1
    simd_float4 qc = {-q.x, -q.y, -q.z, q.w};
    auto mul = [](simd_float4 a, simd_float4 b) {
        return simd_make_float4(
            a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
            a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
            a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
            a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z);
    };
    simd_float4 r = mul(mul(q, simd_make_float4(v.x, v.y, v.z, 0)), qc);
    return simd_make_float3(r.x, r.y, r.z);
}

@interface Renderer : NSObject <MTKViewDelegate>
@end

@implementation Renderer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _scenePSO, _postPSO;
    id<MTLBuffer> _vb;
    id<MTLTexture> _eyeTex[2];
    id<MTLTexture> _depthTex;
    id<MTLDepthStencilState> _depthState;
    float _spin;
    int _frames;
    int _nVerts;
}
- (instancetype)initWithView:(MTKView *)view {
    self = [super init];
    _device = view.device;
    _queue = [_device newCommandQueue];

    // scene: floor + central cube + 6 pillars
    struct Vtx *verts = (struct Vtx *)malloc(sizeof(struct Vtx) * (6 + 7 * 36));
    int nv = 0;
    simd_float3 cols[7] = {
        simd_make_float3(0.25,0.25,0.3), // floor
        simd_make_float3(1,0.2,0.2), simd_make_float3(0.2,1,0.3), simd_make_float3(0.2,0.4,1),
        simd_make_float3(1,0.8,0.1), simd_make_float3(0.9,0.2,0.9), simd_make_float3(0.1,0.9,0.9)
    };
    // floor (2 triangles)
    simd_float3 g[4] = { simd_make_float3(-6,-1.2,-6), simd_make_float3(6,-1.2,-6),
                         simd_make_float3(6,-1.2,6), simd_make_float3(-6,-1.2,6) };
    int gi[6] = {0,1,2,0,2,3};
    for (int k = 0; k < 6; k++) {
        verts[nv].pos = g[gi[k]]; verts[nv].normal = simd_make_float3(0,1,0); verts[nv].color = cols[0]; nv++;
    }
    // cube + piliers (chaque cube = 36 sommets)
    simd_float3 centers[7] = { simd_make_float3(0,0.3,-3), simd_make_float3(-2.5,0.4,-4), simd_make_float3(2.5,0.4,-4),
                               simd_make_float3(-2.5,0.4,-1), simd_make_float3(2.5,0.4,-1), simd_make_float3(0,0.6,-6),
                               simd_make_float3(0,2.5,-3) };
    float scales[7] = {0.5f, 0.4f, 0.4f, 0.4f, 0.4f, 0.6f, 0.3f};
    for (int c = 0; c < 7; c++) {
        simd_float3 fc[6][4] = {
            {simd_make_float3(-1,-1, 1), simd_make_float3( 1,-1, 1), simd_make_float3( 1, 1, 1), simd_make_float3(-1, 1, 1)},
            {simd_make_float3(-1,-1,-1), simd_make_float3(-1, 1,-1), simd_make_float3(-1, 1, 1), simd_make_float3(-1,-1, 1)},
            {simd_make_float3( 1,-1,-1), simd_make_float3( 1,-1, 1), simd_make_float3( 1, 1, 1), simd_make_float3( 1, 1,-1)},
            {simd_make_float3(-1,-1,-1), simd_make_float3( 1,-1,-1), simd_make_float3( 1,-1, 1), simd_make_float3(-1,-1, 1)},
            {simd_make_float3(-1, 1,-1), simd_make_float3(-1, 1, 1), simd_make_float3( 1, 1, 1), simd_make_float3( 1, 1,-1)},
            {simd_make_float3(-1,-1,-1), simd_make_float3( 1,-1,-1), simd_make_float3(-1, 1,-1), simd_make_float3( 1, 1,-1)},
        };
        simd_float3 fn[6] = { simd_make_float3(0,0,1), simd_make_float3(0,0,-1), simd_make_float3(1,0,0),
                              simd_make_float3(-1,0,0), simd_make_float3(0,1,0), simd_make_float3(0,-1,0) };
        int idx[6] = {0,1,2,0,2,3};
        for (int f = 0; f < 6; f++)
            for (int k = 0; k < 6; k++) {
                verts[nv].pos = fc[f][idx[k]] * (scales[c] * 0.5f) + centers[c];
                verts[nv].normal = fn[f];
                verts[nv].color = cols[1 + (c % 6)];
                nv++;
            }
    }
    NSLog(@"[demo6dof] verts: nv=%d v0=(%.2f %.2f %.2f) v6=(%.2f %.2f %.2f) v7=(%.2f %.2f %.2f)",
          nv, verts[0].pos.x, verts[0].pos.y, verts[0].pos.z,
          verts[6].pos.x, verts[6].pos.y, verts[6].pos.z,
          verts[7].pos.x, verts[7].pos.y, verts[7].pos.z);
    _vb = [_device newBufferWithBytes:verts length:sizeof(struct Vtx) * nv options:MTLResourceStorageModeShared];
    free(verts);
    _nVerts = nv;

    NSError *err = nil;
    id<MTLLibrary> lib = [_device newLibraryWithSource:[NSString stringWithUTF8String:kSceneShaderSrc] options:nil error:&err];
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
    NSLog(@"[demo6dof] scenePSO=%@ err=%@ nVerts=%d vb=%@", _scenePSO ? @"OK" : @"NIL", err, _nVerts, _vb ? @"OK" : @"NIL");

    id<MTLLibrary> lib2 = [_device newLibraryWithSource:[NSString stringWithUTF8String:kPostShaderSrc] options:nil error:&err];
    MTLRenderPipelineDescriptor *pd2 = [MTLRenderPipelineDescriptor new];
    pd2.vertexFunction = [lib2 newFunctionWithName:@"vmain"];
    pd2.fragmentFunction = [lib2 newFunctionWithName:@"fmain"];
    pd2.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    _postPSO = [_device newRenderPipelineStateWithDescriptor:pd2 error:&err];
    NSLog(@"[demo6dof] postPSO=%@ err=%@", _postPSO ? @"OK" : @"NIL", err);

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
    _spin += 0.004f;
    _frames++;
    wmr_state st;
    wmr_rt_get_state(&st);
    if (getenv("WMR_FIXED_POSE")) { /* visual test: identity pose */
        memset(&st.head, 0, sizeof(st.head));
        st.head.orientation.w = 1;
        st.eyes[0].position.x = -st.ipd / 2;
        st.eyes[1].position.x = st.ipd / 2;
        st.eyes[0].orientation.w = st.eyes[1].orientation.w = 1;
        st.mode = 2;
    }
    if (_frames % 120 == 0)
        fprintf(stderr, "[demo6dof] mode=%d pos=(%+.3f %+.3f %+.3f) q=(%+.3f %+.3f %+.3f %+.3f) imu=%.0fHz vo=%.1fHz\n",
                st.mode, st.head.position.x, st.head.position.y, st.head.position.z,
                st.head.orientation.x, st.head.orientation.y, st.head.orientation.z, st.head.orientation.w,
                st.imu_hz, st.vo_hz);

    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable) return;
    id<MTLCommandBuffer> cb = [_queue commandBuffer];

    simd_float4 hq = simd_make_float4(st.head.orientation.x, st.head.orientation.y, st.head.orientation.z, st.head.orientation.w);
    simd_float3 hp = simd_make_float3(st.head.position.x, st.head.position.y, st.head.position.z);

    for (int eye = 0; eye < 2; eye++) {
        simd_float3 eyePos = simd_make_float3(st.eyes[eye].position.x, st.eyes[eye].position.y, st.eyes[eye].position.z);
        simd_float3 c0 = quat_rotate(hq, simd_make_float3(1,0,0));
        simd_float3 c1 = quat_rotate(hq, simd_make_float3(0,1,0));
        simd_float3 c2 = quat_rotate(hq, simd_make_float3(0,0,1));
        simd_float4x4 vview = mat4_cols(
            simd_make_float4(c0.x, c1.x, c2.x, 0),
            simd_make_float4(c0.y, c1.y, c2.y, 0),
            simd_make_float4(c0.z, c1.z, c2.z, 0),
            simd_make_float4(-simd_dot(c0, eyePos), -simd_dot(c1, eyePos), -simd_dot(c2, eyePos), 1));
        float fov = 100.0f * (float)M_PI / 180.0f, fn = 0.05f, ff = 100.0f, tf = 1.0f / tanf(fov/2);
        simd_float4x4 proj = mat4_cols(
            simd_make_float4(tf, 0, 0, 0),
            simd_make_float4(0, tf, 0, 0),
            simd_make_float4(0, 0, ff/(fn-ff), -1),
            simd_make_float4(0, 0, ff*fn/(fn-ff), 0));
        // scene slowly rotating
        float ca = cosf(_spin), sa = sinf(_spin);
        simd_float4x4 rotY = mat4_cols(
            simd_make_float4(ca, 0, -sa, 0), simd_make_float4(0, 1, 0, 0),
            simd_make_float4(sa, 0, ca, 0), simd_make_float4(0, 0, 0, 1));

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _eyeTex[eye];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.03, 0.03, 0.07, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = _depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:_scenePSO];
        [enc setDepthStencilState:_depthState];
        [enc setVertexBuffer:_vb offset:0 atIndex:0];
        [enc setViewport:(MTLViewport){0, 0, (double)EYE_W, (double)EYE_H, 0, 1}];
        struct { simd_float4x4 viewProj; simd_float4x4 model; } u;
        u.viewProj = simd_mul(proj, vview);
        u.model = rotY;
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_nVerts];
        [enc endEncoding];
    }

    BOOL raw = getenv("WMR_RAW") != NULL;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (raw) {
        rp.depthAttachment.texture = _depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    }
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (raw) {
        static int once; if (!once++) NSLog(@"[demo6dof] RAW branch active, brute=%d", getenv("WMR_BRUTE") != NULL);
        [enc setRenderPipelineState:_scenePSO];
        [enc setDepthStencilState:_depthState];
        [enc setVertexBuffer:_vb offset:0 atIndex:0];
        [enc setViewport:(MTLViewport){0, 0, (double)PANEL_W, (double)PANEL_H, 0, 1}];
        struct { simd_float4x4 viewProj; simd_float4x4 model; } u;
        simd_float3 c0 = quat_rotate(hq, simd_make_float3(1,0,0));
        simd_float3 c1 = quat_rotate(hq, simd_make_float3(0,1,0));
        simd_float3 c2 = quat_rotate(hq, simd_make_float3(0,0,1));
        simd_float4x4 vview = mat4_cols(
            simd_make_float4(c0.x, c1.x, c2.x, 0),
            simd_make_float4(c0.y, c1.y, c2.y, 0),
            simd_make_float4(c0.z, c1.z, c2.z, 0),
            simd_make_float4(-simd_dot(c0, hp), -simd_dot(c1, hp), -simd_dot(c2, hp), 1));
        float fov = 100.0f * (float)M_PI / 180.0f, fn = 0.05f, ff = 100.0f, tf = 1.0f / tanf(fov/2);
        simd_float4x4 proj = mat4_cols(
            simd_make_float4(tf/2, 0, 0, 0),
            simd_make_float4(0, tf, 0, 0),
            simd_make_float4(0, 0, ff/(fn-ff), -1),
            simd_make_float4(0, 0, ff*fn/(fn-ff), 0));
        if (getenv("WMR_BRUTE")) {
            /* giant unit cube, identity matrix: should fill the screen */
            u.viewProj = mat4_cols(simd_make_float4(1,0,0,0), simd_make_float4(0,1,0,0),
                                   simd_make_float4(0,0,1,0), simd_make_float4(0,0,0,1));
            u.model = mat4_cols(simd_make_float4(0.5,0,0,0), simd_make_float4(0,0.5,0,0),
                                simd_make_float4(0,0,0.5,0), simd_make_float4(0,0,0,1));
        } else {
            u.viewProj = simd_mul(proj, vview);
            u.model = mat4_cols(simd_make_float4(1,0,0,0), simd_make_float4(0,1,0,0),
                               simd_make_float4(0,0,1,0), simd_make_float4(0,0,0,1));
        }
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_nVerts];
        [enc endEncoding];
        [cb presentDrawable:drawable];
        [cb commit];
        return;
    }
    [enc setRenderPipelineState:_postPSO];
    float cx = 717.78f, cy = 713.92f, k1 = 5.202e-07f, k2 = -1.146e-13f, k3 = 1.691e-18f;
    for (int eye = 0; eye < 2; eye++) {
        struct { simd_float2 center; float k1, k2, k3; } p;
        p.center = eye == 0 ? simd_make_float2(cx, cy) : simd_make_float2(PANEL_W - cx, cy);
        p.k1 = k1; p.k2 = k2; p.k3 = k3;
        [enc setViewport:(MTLViewport){(double)(eye * EYE_W), 0, (double)EYE_W, (double)EYE_H, 0, 1}];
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
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens)
        if ([s.localizedName containsString:@"MR"]) screen = s;
    NSLog(@"[demo6dof] display: %@ %@", screen.localizedName, NSStringFromRect(screen.frame));
    NSRect frame = screen.frame;
    _window = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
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
    [NSApp activateIgnoringOtherApps:YES];
    [NSCursor hide];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }
@end

int main(int argc, char **argv) {
    if (wmr_rt_init() != 0) { fprintf(stderr, "wmr_rt_init KO\n"); return 1; }
    fprintf(stderr, "[demo6dof] runtime OK (IPD via state)\n");
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    wmr_rt_shutdown();
    return 0;
}
