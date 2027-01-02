#import "esp.h"
#import "GameLogic.h"
#import "mahoa.h"
#import "MDShield.h"
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <cmath>
#include <cstdint>
#include <climits>

// Khai báo biến chứa mảng ảnh Súng từ WeaponTextures.mm
extern NSMutableDictionary *gWeaponTextures;

static constexpr int kEspAnkleStabSlots = 1024;
struct ESPAnkleStabEntry {
    uint64_t pawn = 0;
    uint32_t touch = 0;
    bool valid = false;
    CFTimeInterval lastT = 0.0;
    float bodyH = 0.0f;
    float dx = 0.0f;
    float dz = 0.0f;
};
static ESPAnkleStabEntry g_ankleStab[kEspAnkleStabSlots];
static uint32_t g_ankleStabClock = 1;

// NOTE: templates (ReadAddr<T>) and C++ types (Vector3) CANNOT be inside
// extern "C" — so the imports stay above; only the ESP entry points that
// esp.h declares with C linkage get wrapped below.

#ifdef __cplusplus
extern "C" {
#endif

void ESPAnkleStabilizerReset(void);
static Vector3 g_espCurrentDispDelta = {0.0f, 0.0f, 0.0f};
void ESPSetCurrentDispDelta(float dx, float dy, float dz);
void ESPSetCurrentDispDelta(float dx, float dy, float dz) {
    g_espCurrentDispDelta.x = dx;
    g_espCurrentDispDelta.y = dy;
    g_espCurrentDispDelta.z = dz;
}

void ESPAnkleStabilizerReset(void) {
    memset(g_ankleStab, 0, sizeof(g_ankleStab));
    g_ankleStabClock = 1;
    g_espCurrentDispDelta = {0.0f, 0.0f, 0.0f};
}

static inline float Clamp01f(float v) {
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

// ==========================================
// TỐI ƯU HÓA BỘ NHỚ FONT
// ==========================================
static UIFont *cachedFonts[40] = {nil};

UIFont *GetCustomFont(CGFloat size) {
    int intSize = (int)roundf(size);
    if (intSize >= 4 && intSize < 40) {
        if (!cachedFonts[intSize]) {
            cachedFonts[intSize] = [UIFont fontWithName:NSSENCRYPT("arialbd") size:(CGFloat)intSize] ?: [UIFont boldSystemFontOfSize:(CGFloat)intSize];
        }
        return cachedFonts[intSize];
    }
    return [UIFont fontWithName:NSSENCRYPT("arialbd") size:size] ?: [UIFont boldSystemFontOfSize:size];
}

// Snapline rays go through ESPAddFanRay in esp.h, not a per-player subpath
// helper like the circle and rect ones below. The reasoning, including why
// batching them as rectangles was tried and did not work, is written there
// because it is the kind of thing that gets "fixed" back without being read.

static inline void ESPAddCircle(CGMutablePathRef path, CGPoint center, CGFloat radius) {
    if (!path) return;
    CGRect rect = CGRectMake(center.x - radius, center.y - radius, radius * 2.0f, radius * 2.0f);
    CGPathAddEllipseInRect(path, NULL, rect);
}

// ==========================================
// TÊN NGƯỜI CHƠI → GEOMETRY
// ==========================================
// The glyph outlines for a string, appended to dst. Every character becomes its
// own set of subpaths inside the one path, so the whole frame's worth of nicknames
// is a single CAShapeLayer filled once.
//
// Why not a CATextLayer: the ESP host window is created at alpha 0 and never
// raised (StartESPHost in esp/hud/DirectOverlay.mm), so nothing drawn inside this
// process is ever seen. The only thing that reaches the screen is a CGPath handed
// to SpringBoard by SBRemotePushESPFrame, so the name has to be geometry. See the
// name plate section in ESPRenderPawnCore for where the strings come from.
//
// Two things this gets wrong if they are done the obvious way, both of which look
// fine until they do not:
//
// 1. Y axis. Everything else in this file is UIKit: WorldToScreenLayer returns y
//    growing downwards (UnityMath.mm subtracts the projected y from the middle of
//    the viewport), the box's top is the smaller of the head and toe y, and the
//    health bar is at y - barGap, that is, above. CoreText hands back outlines in
//    font space, y growing upwards from the baseline. Placing one into the other
//    unchanged draws every glyph the right way up in a space that runs the other
//    way, which reads as mirrored along the baseline. So one scale of -1 on y and
//    then the translation, which is what CGAffineTransformMake(1, 0, 0, -1, x, y)
//    does. sb_text_glyphs in remote/SpringBoardOverlay.m does the same thing for
//    the counter, and that one is known to draw right way up on the device.
//
// 2. Joining the glyphs. CGPathAddPath per glyph is not tidiness. Each outline is
//    its own closed subpaths, and dropping the moveTo to run the characters
//    together as one polyline leaves zero area between one letter and the next.
//    A filled layer draws zero area as nothing, so on this layer that shortcut
//    would look perfect; on any stroked layer the same path is a cable strung from
//    the last point of one character to the first of the next. This layer is
//    filled, so the bug would sit here looking right until somebody stroked it.
//
// The font is the counter's, resolved by name in esp.mm, so the digits in the
// corner and the nicknames over the boxes are one typeface and not two.
//
// Frame semantics match addText:, which passes kCAAlignmentCenter for every ESP
// label: centred horizontally, and vertically by centring the font's ascent and
// descent in the frame. That is the baseline sb_text_glyphs derives for the
// counter, and it is why the text does not jump when the path replaces the
// CATextLayer it used to be drawn by.
static CTFontRef ESPCachedTextFont(CGFloat size, int *outSlot) {
    static CTFontRef s_font[24] = {NULL};
    static CGFloat s_size[24] = {0};
    const int slot = (int)(size * 4.0) - 15;   // 3.75 -> 0, 9.50 -> 23
    if (outSlot) *outSlot = -1;
    if (slot >= 0 && slot < 24) {
        if (outSlot) *outSlot = slot;
        if (s_font[slot] && fabs(s_size[slot] - size) < 0.2) {
            return s_font[slot];
        }
        CTFontRef made = ESPNameTextCTFont(size);
        if (made) {
            if (s_font[slot]) CFRelease(s_font[slot]);
            s_font[slot] = made;
            s_size[slot] = size;
            return made;
        }
        return s_font[slot];
    }
    return ESPNameTextCTFont(size);
}

static double ESPMeasureTextWidth(NSString *s, CGFloat size) {
    if (!s.length || size <= 0.5f) return 0.0;
    int fontSlot = -1;
    CTFontRef font = ESPCachedTextFont(size, &fontSlot);
    if (!font) return 0.0;
    enum { kMaxGlyphs = 48 };
    if (s.length > (NSUInteger)kMaxGlyphs) s = [s substringToIndex:(NSUInteger)kMaxGlyphs];
    const CFIndex n = (CFIndex)s.length;
    if (n <= 0) { if (fontSlot < 0) CFRelease(font); return 0.0; }
    UniChar ch[kMaxGlyphs];
    [s getCharacters:ch range:NSMakeRange(0, (NSUInteger)n)];
    CGGlyph glyphs[kMaxGlyphs];
    CGSize advances[kMaxGlyphs];
    double totalW = 0.0;
    if (CTFontGetGlyphsForCharacters(font, ch, glyphs, n)) {
        totalW = CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, glyphs, advances, n);
    } else {
        for (CFIndex i = 0; i < n; i++) {
            CGGlyph g = 0;
            CGSize adv = CGSizeZero;
            if (CTFontGetGlyphsForCharacters(font, ch + i, &g, 1) && g != 0) {
                CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &g, &adv, 1);
                totalW += adv.width;
            } else {
                CTFontRef fb = CTFontCreateForString(font, (__bridge CFStringRef)s, CFRangeMake(i, 1));
                if (fb) {
                    CGGlyph fg = 0;
                    if (CTFontGetGlyphsForCharacters(fb, ch + i, &fg, 1) && fg != 0) {
                        CTFontGetAdvancesForGlyphs(fb, kCTFontOrientationHorizontal, &fg, &adv, 1);
                        totalW += adv.width;
                    }
                    CFRelease(fb);
                }
            }
        }
    }
    if (fontSlot < 0) CFRelease(font);
    return totalW;
}

static void ESPAddRoundedRectCorners(CGMutablePathRef path, CGRect r, CGFloat rad,
                                     bool roundTL, bool roundTR, bool roundBL, bool roundBR) {
    if (!path || r.size.width <= 0.0f || r.size.height <= 0.0f) return;
    CGFloat maxR = fminf(r.size.width * 0.5f, r.size.height * 0.5f);
    if (rad > maxR) rad = maxR;
    if (rad <= 0.25f) {
        CGPathAddRect(path, NULL, r);
        return;
    }
    const CGFloat minX = CGRectGetMinX(r), maxX = CGRectGetMaxX(r);
    const CGFloat minY = CGRectGetMinY(r), maxY = CGRectGetMaxY(r);
    const CGFloat rTL = roundTL ? rad : 0.0f;
    const CGFloat rTR = roundTR ? rad : 0.0f;
    const CGFloat rBR = roundBR ? rad : 0.0f;
    const CGFloat rBL = roundBL ? rad : 0.0f;

    CGPathMoveToPoint(path, NULL, minX + rTL, minY);
    CGPathAddLineToPoint(path, NULL, maxX - rTR, minY);
    if (rTR > 0.0f) CGPathAddQuadCurveToPoint(path, NULL, maxX, minY, maxX, minY + rTR);
    CGPathAddLineToPoint(path, NULL, maxX, maxY - rBR);
    if (rBR > 0.0f) CGPathAddQuadCurveToPoint(path, NULL, maxX, maxY, maxX - rBR, maxY);
    CGPathAddLineToPoint(path, NULL, minX + rBL, maxY);
    if (rBL > 0.0f) CGPathAddQuadCurveToPoint(path, NULL, minX, maxY, minX, maxY - rBL);
    CGPathAddLineToPoint(path, NULL, minX, minY + rTL);
    if (rTL > 0.0f) CGPathAddQuadCurveToPoint(path, NULL, minX, minY, minX + rTL, minY);
    CGPathCloseSubpath(path);
}

static void ESPAppendTextPath(CGMutablePathRef dst, NSString *s, CGRect frame, CGFloat size) {
    if (!dst || !s.length || size <= 0.5f) return;
    if (frame.size.width <= 0.0 || frame.size.height <= 0.0) return;

    int fontSlot = -1;
    CTFontRef font = ESPCachedTextFont(size, &fontSlot);
    if (!font) return;

    enum { kMaxGlyphs = 48 };
    if (s.length > (NSUInteger)kMaxGlyphs) s = [s substringToIndex:(NSUInteger)kMaxGlyphs];
    const CFIndex n = (CFIndex)s.length;
    if (n <= 0) { if (fontSlot < 0) CFRelease(font); return; }

    UniChar ch[kMaxGlyphs];
    [s getCharacters:ch range:NSMakeRange(0, (NSUInteger)n)];

    CGGlyph glyphs[kMaxGlyphs];
    CGSize advances[kMaxGlyphs];
    CTFontRef fbFonts[kMaxGlyphs] = {NULL};
    double totalW = 0.0;
    if (CTFontGetGlyphsForCharacters(font, ch, glyphs, n)) {
        totalW = CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal,
                                           glyphs, advances, n);
    } else {
        for (CFIndex i = 0; i < n; i++) {
            CGGlyph g = 0;
            if (CTFontGetGlyphsForCharacters(font, ch + i, &g, 1) && g != 0) {
                glyphs[i] = g;
                CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &g, &advances[i], 1);
            } else {
                CTFontRef fb = CTFontCreateForString(font, (__bridge CFStringRef)s, CFRangeMake(i, 1));
                CGGlyph fg = 0;
                if (fb && CTFontGetGlyphsForCharacters(fb, ch + i, &fg, 1) && fg != 0) {
                    glyphs[i] = fg;
                    fbFonts[i] = fb;
                    CTFontGetAdvancesForGlyphs(fb, kCTFontOrientationHorizontal, &fg, &advances[i], 1);
                } else {
                    if (fb) CFRelease(fb);
                    glyphs[i] = 0;
                    advances[i] = CGSizeZero;
                }
            }
            totalW += advances[i].width;
        }
    }
    if (totalW <= 0.0) {
        for (CFIndex i = 0; i < n; i++) if (fbFonts[i]) CFRelease(fbFonts[i]);
        if (fontSlot < 0) CFRelease(font);
        return;
    }

    const double ascent  = CTFontGetAscent(font);
    const double descent = CTFontGetDescent(font);
    const double dx = frame.origin.x + (frame.size.width - totalW) * 0.5;
    const double dy = frame.origin.y + (frame.size.height + ascent + descent) * 0.5 - descent;

    enum { kGlyphCacheMask = 511 };
    typedef struct {
        int       slot;
        CGGlyph   glyph;
        CGPathRef path;
    } CachedGlyphOutline;
    static CachedGlyphOutline s_glyphCache[kGlyphCacheMask + 1] = {};

    double penX = dx;
    for (CFIndex i = 0; i < n; i++) {
        const CGGlyph gl = glyphs[i];
        if (gl != 0) {
            if (fbFonts[i]) {
                CGAffineTransform m = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, penX, dy);
                CGPathRef g = CTFontCreatePathForGlyph(fbFonts[i], gl, &m);
                if (g) { CGPathAddPath(dst, NULL, g); CGPathRelease(g); }
            } else if (fontSlot >= 0) {
                const uint32_t h = (((uint32_t)fontSlot * 131u) ^ (uint32_t)gl) & (uint32_t)kGlyphCacheMask;
                CGPathRef basePath = NULL;
                if (s_glyphCache[h].path &&
                    s_glyphCache[h].slot == fontSlot &&
                    s_glyphCache[h].glyph == gl) {
                    basePath = s_glyphCache[h].path;
                } else {
                    CGAffineTransform flip = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, 0.0, 0.0);
                    CGPathRef built = CTFontCreatePathForGlyph(font, gl, &flip);
                    if (built) {
                        if (s_glyphCache[h].path) CGPathRelease(s_glyphCache[h].path);
                        s_glyphCache[h].slot = fontSlot;
                        s_glyphCache[h].glyph = gl;
                        s_glyphCache[h].path = built;
                        basePath = built;
                    }
                }
                if (basePath) {
                    CGAffineTransform tr = CGAffineTransformMakeTranslation(penX, dy);
                    CGPathAddPath(dst, &tr, basePath);
                }
            } else {
                CGAffineTransform m = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, penX, dy);
                CGPathRef g = CTFontCreatePathForGlyph(font, gl, &m);
                if (g) { CGPathAddPath(dst, NULL, g); CGPathRelease(g); }
            }
        }
        if (fbFonts[i]) CFRelease(fbFonts[i]);
        penX += advances[i].width;
    }
    if (fontSlot < 0) CFRelease(font);
}

// drawRing, not aimbotEnabled. The flag used to be the aimbot's, and the
// argument name still said so after the caller stopped passing it, which is how
// a reader ends up believing the ring belongs to the aimbot. It is a switch in
// its own right now. fovRadius is a screen radius in points, nothing to do with
// aim range.
BOOL RenderFOVCirclePath(
    CGMutablePathRef path,
    float viewWidth,
    float viewHeight,
    BOOL drawRing,
    float fovRadius
) {
    if (!path || !drawRing || fovRadius <= 0) return NO;
    // FIX "FOV hình vuông": SB mirror serializer (serFunc) flatten curve → line,
    // AddEllipse thành gạch vuông. Vẽ polyline 72 đoạn — giữ nguyên hình tròn
    // qua cả in-app layer lẫn mirror path (chỉ có Move/Line ops).
    const int kSegs = 72;
    const float cx = viewWidth / 2.0f;
    const float cy = viewHeight / 2.0f;
    const float kTwoPi = 6.28318530718f;
    for (int i = 0; i <= kSegs; i++) {
        const float a = (float)i * kTwoPi / (float)kSegs;
        const float px = cx + cosf(a) * fovRadius;
        const float py = cy + sinf(a) * fovRadius;
        if (i == 0) CGPathMoveToPoint(path, NULL, px, py);
        else        CGPathAddLineToPoint(path, NULL, px, py);
    }
    CGPathCloseSubpath(path);
    return YES;
}

void RenderTotalEnemyCount(ESPAddTextCallback textCallback, void *callbackContext, int totalCount, float layerWidth) {
    if (!textCallback || totalCount < 0) return;
    NSString *countStr = [NSString stringWithFormat:@"%d", totalCount];

    // [FIX LAG]: Bỏ tính toán size font, cấp khung rộng và ép tự căn giữa (NO)
    textCallback(callbackContext, countStr, CGRectMake((layerWidth / 2.0f) - 50.0f, 45.0f, 100.0f, 35.0f), [UIColor redColor], 26.0f, NO);
}

// ==========================================
// HÀM ĐỌC ID SÚNG
// ==========================================
uint32_t CurrentWeaponID(uint64_t PawnObject) {
    if (!isVaildPtr(PawnObject)) return UINT32_MAX;

    uint32_t weaponID = ReadAddr<uint32_t>(PawnObject + 0x13C);
    if (weaponID == 0) return 1; // Fallback về 1 (Tay không)

    return weaponID;
}

// ==========================================
// HÀM FALLBACK TÊN SÚNG
// ==========================================
NSString* WeaponNameForPlayerNS(uint64_t PawnObject) {
    uint32_t wid = CurrentWeaponID(PawnObject);
    if (wid == UINT32_MAX) return @"";

    switch(wid) {
        case 0:
        case 1:   return MD_OBF_STR("Bare Hands");
        case 2:   return MD_OBF_STR("M4A1");
        case 4:   return MD_OBF_STR("AWM");
        case 5:   return MD_OBF_STR("M1014");
        case 6:   return MD_OBF_STR("AK47");
        case 7:   return MD_OBF_STR("UMP");
        case 8:   return MD_OBF_STR("MP5");
        case 9:   return MD_OBF_STR("Desert Eagle");
        case 15:  return MD_OBF_STR("MP40");
        case 16:  return MD_OBF_STR("Pan");
        case 21:  return MD_OBF_STR("Kar98k");
        case 28:  return MD_OBF_STR("XM8");
        case 30:  return MD_OBF_STR("M60");
        case 41:  return MD_OBF_STR("M1887");
        case 45:  return MD_OBF_STR("M82B");
        case 48:  return MD_OBF_STR("Woodpecker");
        case 50:  return MD_OBF_STR("MAG-7");
        case 1204:return MD_OBF_STR("Grenade");
        default:  return [NSString stringWithFormat:MD_OBF_STR("Gun %d"), wid];
    }
}

// ============================================================
// CORE RENDER — dùng cho fast path (RenderESPForPawnEx). Nhận sẵn head/hip/bot/knocked
// từ caller để fast path khỏi đọc lại memory (tránh double reads
// trong trận đông người). Bones/chân vẫn được đọc từ PawnObject.
// ============================================================
static void ESPRenderPawnCore(
    ESPGeometryBuffers *buffers,
    ESPAddTextCallback textCallback,
    ESPAddImageCallback imageCallback,
    void *callbackContext,
    uint64_t PawnObject,
    int CurHP,
    int MaxHP,
    float dis,
    float *matrix,
    float layerWidth,
    float layerHeight,
    float matrixVpWidth,
    float matrixVpHeight,
    float headX, float headY, float headZ,
    float hipX, float hipY, float hipZ,
    int isBotFlag,
    int isKnockedFlag
) {
    if (dis > 400.0f || !buffers || !matrix || !PawnObject || dis < 1.0f) return;
    if (headX == 0.0f && headY == 0.0f && headZ == 0.0f) return;

    // MaxHP arrives from the collect loop, which has already validated it via
    // GamePRI::SnapshotHP (OverlayHealth::Snapshot). If invalid, skip health bar
    // rather than fabricating MaxHP = 200.
    const bool validMaxHP = (MaxHP > 0 && MaxHP <= 10000 && CurHP > 0 && CurHP <= MaxHP);

    const bool isKnocked = (isKnockedFlag != 0);
    const bool isBot = (isBotFlag != 0);

    Vector3 HeadPos; HeadPos.x = headX; HeadPos.y = headY; HeadPos.z = headZ;
    Vector3 HipPos;  HipPos.x = hipX;  HipPos.y = hipY;  HipPos.z = hipZ;

    // Early viewport cull before nickname reads and ankle transform walks:
    // off-screen pawns never draw boxes, snaplines, names, or health bars.
    const Vector3 headScreen = WorldToScreenLayer(HeadPos, matrix, matrixVpWidth, matrixVpHeight, layerWidth, layerHeight);
    const bool headOnScreen = std::isfinite(headScreen.x) && std::isfinite(headScreen.y) &&
                              headScreen.z > 0.001f &&
                              headScreen.x >= 0.0f && headScreen.x <= layerWidth &&
                              headScreen.y >= 0.0f && headScreen.y <= layerHeight;
    if (!headOnScreen) return;

    NSString *Name = nil;
    if (isName || isEspBot) Name = GetNickName(PawnObject);
    if (!Name || Name.length == 0) Name = isBot ? MD_OBF_STR("BOT") : MD_OBF_STR("Player");

    auto validBonePos = [&](const Vector3 &v) -> bool {
        return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z) &&
               (fabsf(v.x) > 0.1f || fabsf(v.y) > 0.1f || fabsf(v.z) > 0.1f) &&
               Vector3::Distance(v, HipPos) <= 3.0f;
    };

    const Vector3 leftAnkle  = getPositionExt(getLeftAnkle(PawnObject));
    const Vector3 rightAnkle = getPositionExt(getRightAnkle(PawnObject));
    Vector3 feet = HipPos;
    feet.y -= 0.85f;
    const bool leftOk  = validBonePos(leftAnkle);
    const bool rightOk = validBonePos(rightAnkle);
    if (leftOk && rightOk) {
        feet = (leftAnkle + rightAnkle) * 0.5f;
    } else if (leftOk) {
        feet = leftAnkle;
    } else if (rightOk) {
        feet = rightAnkle;
    }
    feet.y -= 0.08f;

    // Height-only footstep-bob damping on ankle midpoint; keep XZ direct so boxes
    // remain 100% phase-locked to live HeadPos and ViewMatrix during strafing/jumps.
    {
        g_ankleStabClock++;
        const CFTimeInterval nowA = CACurrentMediaTime();

        uint64_t h = (PawnObject ^ (PawnObject >> 17) ^ (PawnObject >> 33)) * 0x9E3779B97F4A7C15ULL;
        int base = (int)((h >> 32) & (kEspAnkleStabSlots - 1));
        int slotIdx = -1;
        int oldestIdx = base;
        uint32_t oldestTouch = UINT32_MAX;
        for (int p = 0; p < 8; p++) {
            int idx = (base + p) & (kEspAnkleStabSlots - 1);
            if (g_ankleStab[idx].pawn == PawnObject) { slotIdx = idx; break; }
            if (g_ankleStab[idx].pawn == 0 || (nowA - g_ankleStab[idx].lastT) > 2.0) {
                slotIdx = idx;
                g_ankleStab[idx] = ESPAnkleStabEntry{};
                g_ankleStab[idx].pawn = PawnObject;
                break;
            }
            if (g_ankleStab[idx].touch < oldestTouch) {
                oldestTouch = g_ankleStab[idx].touch;
                oldestIdx = idx;
            }
        }
        if (slotIdx < 0) {
            slotIdx = oldestIdx;
            g_ankleStab[slotIdx] = ESPAnkleStabEntry{};
            g_ankleStab[slotIdx].pawn = PawnObject;
        }

        ESPAnkleStabEntry &ae = g_ankleStab[slotIdx];
        const float rawH = fmaxf(0.35f, fminf(2.40f, HeadPos.y - feet.y));
        const float rawDx = isKnocked ? (feet.x - HeadPos.x) : (HipPos.x - HeadPos.x);
        const float rawDz = isKnocked ? (feet.z - HeadPos.z) : (HipPos.z - HeadPos.z);
        const float dtA = (ae.lastT > 0.0) ? (float)(nowA - ae.lastT) : 0.0f;

        if (!ae.valid || dtA <= 0.0f || dtA > 0.15f || fabsf(rawH - ae.bodyH) > 0.85f) {
            ae.bodyH = rawH;
            ae.dx = rawDx;
            ae.dz = rawDz;
            ae.valid = true;
        } else {
            const float dhAbs = fabsf(rawH - ae.bodyH);
            const float cutoffH = (dhAbs < 0.22f)
                ? 3.5f
                : (3.5f + 28.0f * fminf((dhAbs - 0.22f) / 0.25f, 1.0f));
            const float aH = 1.0f - expf(-2.0f * 3.14159265f * cutoffH * dtA);
            ae.bodyH += aH * (rawH - ae.bodyH);
            ae.dx = rawDx;
            ae.dz = rawDz;
        }
        ae.lastT = nowA;
        ae.touch = g_ankleStabClock;
        feet.y = HeadPos.y - ae.bodyH;
        feet.x = HeadPos.x + ae.dx;
        feet.z = HeadPos.z + ae.dz;
    }

    Vector3 HeadTop = HeadPos;
    HeadTop.y += 0.14f;
    Vector3 w2sHead = WorldToScreenLayer(HeadTop, matrix, matrixVpWidth, matrixVpHeight, layerWidth, layerHeight);
    Vector3 w2sFeet = WorldToScreenLayer(feet,    matrix, matrixVpWidth, matrixVpHeight, layerWidth, layerHeight);
    Vector3 w2sHip  = WorldToScreenLayer(HipPos,  matrix, matrixVpWidth, matrixVpHeight, layerWidth, layerHeight);

    if (w2sHead.z <= 0.001f || w2sFeet.z <= 0.001f ||
        !std::isfinite(w2sHead.x) || !std::isfinite(w2sHead.y) ||
        !std::isfinite(w2sFeet.x) || !std::isfinite(w2sFeet.y)) return;

    // ==========================================
    // THUẬT TOÁN BOX SMOOTH (MINDOKERNEL _0xEDR2862_.mm)
    // - Đáy box lấy trung điểm 2 cổ chân (leftAnkle + rightAnkle)*0.5f:
    //   khi chạy 2 chân vung ngược pha nên trung điểm đứng yên tuyệt đối,
    //   triệt tiêu hoàn toàn hiện tượng box phập phồng theo từng bước chân.
    // - Tâm ngang box lấy trung điểm (w2sHead.x + w2sFeet.x)*0.5f:
    //   triệt tiêu dao động lắc đầu khi chạy/bắn.
    // - Công thức liên tục duy nhất, không nhảy ngưỡng ở 1.35m / 0.70m.
    // ==========================================
    const float minY = fminf(w2sHead.y, w2sFeet.y);
    const float maxY = fmaxf(w2sHead.y, w2sFeet.y);
    float boxHeight = maxY - minY;
    if (!std::isfinite(boxHeight) || boxHeight < 2.0f || boxHeight > layerHeight * 3.0f) return;
    const float halfW = boxHeight * (isKnocked ? 0.40f : 0.23f);
    float boxWidth = halfW * 2.0f;
    if (!std::isfinite(boxWidth) || boxWidth < 1.0f || boxWidth > layerWidth * 3.0f) return;
    const float centerX = (!isKnocked && std::isfinite(w2sHip.x) && w2sHip.z > 0.001f)
        ? (w2sHip.x * 0.60f + w2sHead.x * 0.40f)
        : ((w2sHead.x + w2sFeet.x) * 0.5f);
    float x = centerX - halfW;
    float y = minY;
    if (x + boxWidth < 0.0f || x > layerWidth || y + boxHeight < 0.0f || y > layerHeight) return;

    const CGFloat barW   = fmaxf(1.1f, fminf(2.5f, boxWidth * 0.08f));
    const CGFloat barGap = fmaxf(1.6f, fminf(3.6f, boxWidth * 0.08f));
    const CGFloat sx = (CGFloat)x;
    const CGFloat sy = (CGFloat)y;
    const CGFloat sw = fmaxf(3.0f, (CGFloat)boxWidth);
    const CGFloat sh = fmaxf(6.0f, (CGFloat)boxHeight);
    const int orderIdx = g_PlayerDrawIndex++;

    // ---------------------------------------------------------
    // WEAPON
    // ---------------------------------------------------------
    if (isWeapon) {
        float wCX = centerX + 8.5f;
        float wTY = y - 20.0f;
        uint32_t wid = CurrentWeaponID(PawnObject);

        UIImage *wimg = (wid != UINT32_MAX && gWeaponTextures) ? gWeaponTextures[@(wid)] : nil;
        const float wIconH = 14.0f;

        if (wimg && imageCallback) {
            float wScl = wIconH / wimg.size.height;
            float wIconW = wimg.size.width * wScl;
            imageCallback(callbackContext, wimg, CGRectMake(wCX - wIconW/2, wTY - wIconH - 2, wIconW, wIconH));
        } else if (textCallback) {
            NSString *wname = WeaponNameForPlayerNS(PawnObject);
            if (wname && wname.length > 0) {
                textCallback(callbackContext, wname, CGRectMake(wCX - 50.0f, wTY - wIconH - 2, 100.0f, wIconH), [UIColor yellowColor], 6.5f, NO);
            }
        }
    }

    // Unified PANELPC Pill Badge above Box: [ Order# | Name | Distance ]
    CGFloat topAnchorY = sy;
    if (isName || isDis) {
        const float rawLabelSize = fmaxf(6.5f, fminf(8.0f, 320.0f / fmaxf(dis, 1.0f)));
        // Quantize to 0.5pt steps (6.5 / 7.0 / 7.5 / 8.0) so ESPCachedTextFont and
        // s_glyphCache[512] stay hot instead of recreating CTFont/glyph paths per frame.
        const CGFloat labelSize = (CGFloat)(roundf(rawLabelSize * 2.0f) * 0.5f);
        NSString *orderStr = [NSString stringWithFormat:@"%d", orderIdx];
        NSString *midStr = nil;
        if (isName) {
            if (isBot) {
                midStr = (Name.length > 0 && ![Name isEqualToString:@"BOT"])
                    ? [NSString stringWithFormat:NSSENCRYPT("[BOT] %@"), Name]
                    : NSSENCRYPT("[BOT]");
            } else {
                midStr = Name.length > 0 ? Name : NSSENCRYPT("Player");
            }
        }
        NSString *distStr = isDis ? [NSString stringWithFormat:NSSENCRYPT("%dm"), (int)roundf(dis)] : nil;

        const CGFloat leftTextW = (CGFloat)ESPMeasureTextWidth(orderStr, labelSize);
        const CGFloat midTextW  = midStr ? (CGFloat)ESPMeasureTextWidth(midStr, labelSize) : 0.0f;
        const CGFloat distTextW = distStr ? (CGFloat)ESPMeasureTextWidth(distStr, labelSize) : 0.0f;

        const CGFloat padY = 2.2f;
        const CGFloat leftPadX = 3.5f;
        const CGFloat leftW = fmaxf(12.0f, leftTextW + leftPadX * 2.0f);
        const CGFloat midPadX = 4.5f;
        const CGFloat midW = midStr ? (midTextW + midPadX * 2.0f) : 0.0f;
        const CGFloat rightPadX = 3.5f;
        const CGFloat rightW = distStr ? (distTextW + rightPadX * 2.0f) : 0.0f;
        const CGFloat totalW = leftW + midW + rightW;
        const CGFloat pillH = (CGFloat)labelSize + padY * 2.0f;
        const CGFloat startX = (CGFloat)centerX - totalW * 0.5f;
        const CGFloat plateY = sy - pillH - 3.5f;
        topAnchorY = plateY;
        const bool hasRightPill = (midW + rightW) > 0.5f;

        if (buffers->pillOrderBgPath) {
            ESPAddRoundedRectCorners(buffers->pillOrderBgPath,
                                     CGRectMake(startX, plateY, leftW, pillH), 2.5f,
                                     true, !hasRightPill, true, !hasRightPill);
            buffers->pillOrderBgDirty = true;
        }
        if (buffers->pillOrderTextPath) {
            ESPAppendTextPath(buffers->pillOrderTextPath, orderStr,
                              CGRectMake(startX, plateY, leftW, pillH), labelSize);
            buffers->pillOrderTextDirty = true;
        }

        if (hasRightPill && buffers->nameBgPath) {
            ESPAddRoundedRectCorners(buffers->nameBgPath,
                                     CGRectMake(startX + leftW, plateY, midW + rightW, pillH), 2.5f,
                                     false, true, false, true);
        }

        if (midStr) {
            if (buffers->nameTextPath) {
                ESPAppendTextPath(buffers->nameTextPath, midStr,
                                  CGRectMake(startX + leftW, plateY, midW, pillH), labelSize);
                buffers->nameTextDirty = true;
            }
            if (textCallback) {
                textCallback(callbackContext, midStr,
                             CGRectMake(startX + leftW, plateY, midW, pillH),
                             [UIColor whiteColor], labelSize, NO);
            }
        }

        if (distStr) {
            const CGFloat distStartX = startX + leftW + midW;
            if (midStr && buffers->pillDividerPath) {
                CGPathAddRect(buffers->pillDividerPath, NULL,
                              CGRectMake(distStartX - 0.4f, plateY + 2.5f, 0.8f, fmaxf(1.0f, pillH - 5.0f)));
                buffers->pillDividerDirty = true;
            }
            if (buffers->pillDistTextPath) {
                ESPAppendTextPath(buffers->pillDistTextPath, distStr,
                                  CGRectMake(distStartX, plateY, rightW, pillH), labelSize);
                buffers->pillDistTextDirty = true;
            }
            if (textCallback) {
                textCallback(callbackContext, distStr,
                             CGRectMake(distStartX, plateY, rightW, pillH),
                             [UIColor whiteColor], labelSize, NO);
            }
        }
    }

    // ---------------------------------------------------------
    // SNAPLINE (0=Top, 1=Bottom, 2=Center origin -> matching box anchor)
    // ---------------------------------------------------------
    if (isLine && !g_espCrowdNoLines) {
        const int curLinePos = linePos;
        CGPoint lineStart;
        CGPoint lineEnd;
        if (curLinePos == 1) {
            lineStart = CGPointMake(layerWidth * 0.5f, layerHeight - 4.0f);
            lineEnd   = CGPointMake(centerX, sy + sh);
        } else if (curLinePos == 2) {
            lineStart = CGPointMake(layerWidth * 0.5f, layerHeight * 0.5f);
            lineEnd   = CGPointMake(centerX, sy + sh * 0.5f);
        } else {
            lineStart = CGPointMake(layerWidth * 0.5f, 4.0f);
            lineEnd   = CGPointMake(centerX, topAnchorY);
        }

        if (isKnocked) { ESPAddFanRay(buffers->snaplineKnockedPath, lineStart, lineEnd, &buffers->snaplineKnockedFanStarted); buffers->snaplineKnockedDirty = true; }
        else if (isBot) { ESPAddFanRay(buffers->snaplineBotPath, lineStart, lineEnd, &buffers->snaplineBotFanStarted); buffers->snaplineBotDirty = true; }
        else { ESPAddFanRay(buffers->snaplinePath, lineStart, lineEnd, &buffers->snaplineFanStarted); buffers->snaplineDirty = true; }
    }

    // ---------------------------------------------------------
    // BOX
    // ---------------------------------------------------------
    if (isBox) {
        CGRect boxRect = CGRectMake(sx, sy, sw, sh);
        if (isKnocked) { CGPathAddRect(buffers->boxKnockedPath, NULL, boxRect); buffers->boxKnockedDirty = true; }
        else if (isBot) { CGPathAddRect(buffers->boxBotPath, NULL, boxRect); buffers->boxBotDirty = true; }
        else { CGPathAddRect(buffers->boxPath, NULL, boxRect); buffers->boxDirty = true; }
    }

    // ---------------------------------------------------------
    // HEALTH BAR (Vertical left/right side with dark track + 3-tier gradient)
    // ---------------------------------------------------------
    if (isHealth && validMaxHP) {
        float healthRatio = Clamp01f((float)CurHP / (float)MaxHP);
        const CGFloat barFillH = sh * healthRatio;
        const CGFloat barLeft = (healthBarPos == 1) ? (sx + sw + barGap) : (sx - barGap - barW);

        if (buffers->bgFillBlackPath) {
            CGPathAddRect(buffers->bgFillBlackPath, NULL, CGRectMake(barLeft, sy, barW, sh));
            buffers->bgFillBlackDirty = true;
        }
        if (barFillH >= 0.5f) {
            CGMutablePathRef hpTarget = buffers->hpFillGreenPath;
            bool *hpDirtyFlag = &buffers->hpFillGreenDirty;
            if (healthRatio < 0.30f) {
                hpTarget = buffers->hpFillRedPath;
                hpDirtyFlag = &buffers->hpFillRedDirty;
            } else if (healthRatio < 0.65f) {
                hpTarget = buffers->hpFillOrangePath;
                hpDirtyFlag = &buffers->hpFillOrangeDirty;
            }
            CGPathAddRect(hpTarget, NULL, CGRectMake(barLeft, sy + (sh - barFillH), barW, barFillH));
            *hpDirtyFlag = true;
        }
    }
}

void ESPDrawOffscreenAlert360(
    ESPGeometryBuffers *buffers,
    float dirX, float dirY,
    float dis, bool isBot, bool isKnocked,
    float layerWidth, float layerHeight,
    CGRect *placedRects, int *placedCount, int maxPlaced
) {
    (void)isBot;
    if (!buffers || layerWidth < 60.0f || layerHeight < 60.0f || dis < 0.0f || !std::isfinite(dis)) return;

    float len = sqrtf(dirX * dirX + dirY * dirY);
    float ux = 0.0f, uy = 1.0f;
    if (std::isfinite(len) && len > 1e-4f) {
        ux = dirX / len;
        uy = dirY / len;
    }

    const CGFloat cx = layerWidth * 0.5f;
    const CGFloat cy = layerHeight * 0.5f;
    const CGFloat padX = 40.0f;
    const CGFloat padY = 28.0f;
    const CGFloat halfRX = fmaxf(12.0f, cx - padX);
    const CGFloat halfRY = fmaxf(12.0f, cy - padY);
    const float tx = (fabsf(ux) > 1e-4f) ? (float)(halfRX / fabsf(ux)) : 1e9f;
    const float ty = (fabsf(uy) > 1e-4f) ? (float)(halfRY / fabsf(uy)) : 1e9f;
    const float tEdge = fminf(tx, ty);

    CGFloat bx = cx + ux * tEdge;
    CGFloat by = cy + uy * tEdge;

    NSString *distStr = [NSString stringWithFormat:NSSENCRYPT("%dm"), (int)roundf(dis)];
    const CGFloat fontSize = 8.0f;
    const CGFloat textW = (CGFloat)ESPMeasureTextWidth(distStr, fontSize);
    const CGFloat pillW = fmaxf(28.0f, textW + 10.0f);
    const CGFloat pillH = 15.0f;

    const CGFloat minX = fmaxf(padX, pillW * 0.5f + 12.0f);
    const CGFloat maxX = fminf(layerWidth - padX, layerWidth - pillW * 0.5f - 12.0f);
    const CGFloat minY = fmaxf(padY, pillH * 0.5f + 12.0f);
    const CGFloat maxY = fminf(layerHeight - padY, layerHeight - pillH * 0.5f - 12.0f);
    auto clampCenter = [&](CGFloat &x, CGFloat &y) {
        if (x < minX) x = minX;
        if (x > maxX) x = maxX;
        if (y < minY) y = minY;
        if (y > maxY) y = maxY;
    };
    clampCenter(bx, by);

    if (placedRects && placedCount && maxPlaced > 0) {
        auto overlaps = [&](CGFloat x, CGFloat y) -> bool {
            CGRect r = CGRectInset(CGRectMake(x - pillW * 0.5f, y - pillH * 0.5f, pillW, pillH), -2.5f, -2.5f);
            for (int i = 0; i < *placedCount; i++) {
                if (CGRectIntersectsRect(r, placedRects[i])) return true;
            }
            return false;
        };
        if (overlaps(bx, by)) {
            const CGFloat tanX = -uy;
            const CGFloat tanY = ux;
            CGFloat chosenX = bx, chosenY = by;
            bool found = false;
            for (int stepIdx = 0; stepIdx < 8; stepIdx++) {
                const int mag = (stepIdx / 2) + 1;
                const CGFloat sign = (stepIdx & 1) ? -1.0f : 1.0f;
                CGFloat cxCand = bx + tanX * (20.0f * (CGFloat)mag * sign);
                CGFloat cyCand = by + tanY * (20.0f * (CGFloat)mag * sign);
                clampCenter(cxCand, cyCand);
                if (!overlaps(cxCand, cyCand)) {
                    chosenX = cxCand;
                    chosenY = cyCand;
                    found = true;
                    break;
                }
            }
            if (!found) return;
            bx = chosenX;
            by = chosenY;
        }
        if (*placedCount < maxPlaced) {
            placedRects[(*placedCount)++] = CGRectInset(
                CGRectMake(bx - pillW * 0.5f, by - pillH * 0.5f, pillW, pillH), -2.5f, -2.5f);
        }
    }

    // Color-coded outer border + outward directional pointer rendered on existing HP color paths
    // (rasterized under nameBgPath -> leaves crisp 1.5pt colored border around the dark pill).
    CGMutablePathRef accentPath = buffers->hpFillGreenPath;
    bool *accentDirty = &buffers->hpFillGreenDirty;
    if (!isKnocked && dis < 40.0f) {
        accentPath = buffers->hpFillRedPath;
        accentDirty = &buffers->hpFillRedDirty;
    } else if (isKnocked || dis < 80.0f) {
        accentPath = buffers->hpFillOrangePath;
        accentDirty = &buffers->hpFillOrangeDirty;
    }

    if (accentPath) {
        CGRect outerRect = CGRectMake(bx - pillW * 0.5f - 1.5f, by - pillH * 0.5f - 1.5f,
                                      pillW + 3.0f, pillH + 3.0f);
        ESPAddRoundedRectCorners(accentPath, outerRect, 5.5f, true, true, true, true);

        const CGFloat ex = (fabsf(ux) > 1e-4f) ? ((pillW * 0.5f + 1.5f) / fabsf(ux)) : 1e9f;
        const CGFloat ey = (fabsf(uy) > 1e-4f) ? ((pillH * 0.5f + 1.5f) / fabsf(uy)) : 1e9f;
        const CGFloat dOut = fminf(ex, ey);
        const CGFloat tipDist  = dOut + 7.5f;
        const CGFloat baseDist = dOut - 0.5f;
        const CGFloat tipX  = bx + ux * tipDist;
        const CGFloat tipY  = by + uy * tipDist;
        const CGFloat baseX = bx + ux * baseDist;
        const CGFloat baseY = by + uy * baseDist;
        const CGFloat halfBase = 4.0f;
        CGPathMoveToPoint(accentPath, NULL, baseX - uy * halfBase, baseY + ux * halfBase);
        CGPathAddLineToPoint(accentPath, NULL, tipX, tipY);
        CGPathAddLineToPoint(accentPath, NULL, baseX + uy * halfBase, baseY - ux * halfBase);
        CGPathCloseSubpath(accentPath);
        *accentDirty = true;
    }

    CGRect innerRect = CGRectMake(bx - pillW * 0.5f, by - pillH * 0.5f, pillW, pillH);
    if (buffers->nameBgPath) {
        ESPAddRoundedRectCorners(buffers->nameBgPath, innerRect, 4.5f, true, true, true, true);
    }
    if (buffers->nameTextPath) {
        ESPAppendTextPath(buffers->nameTextPath, distStr, innerRect, fontSize);
        buffers->nameTextDirty = true;
    }
}

// ==========================================
// HÀM VẼ ESP — FAST PATH
// Caller (updateFrame) đã đọc sẵn head/hip/bot/knocked trong snapshot
// (tránh double memory reads khi trận đông người)
// ==========================================
void RenderESPForPawnEx(
    ESPGeometryBuffers *buffers,
    ESPAddTextCallback textCallback,
    ESPAddImageCallback imageCallback,
    void *callbackContext,
    uint64_t PawnObject,
    int CurHP,
    int MaxHP,
    float dis,
    float *matrix,
    float layerWidth,
    float layerHeight,
    float matrixVpWidth,
    float matrixVpHeight,
    float headX, float headY, float headZ,
    float hipX, float hipY, float hipZ,
    int isBotFlag,
    int isKnockedFlag
) {
    ESPRenderPawnCore(buffers, textCallback, imageCallback, callbackContext,
                      PawnObject, CurHP, MaxHP, dis, matrix,
                      layerWidth, layerHeight, matrixVpWidth, matrixVpHeight,
                      headX, headY, headZ,
                      hipX, hipY, hipZ,
                      isBotFlag, isKnockedFlag);
}

#ifdef __cplusplus
}
#endif
