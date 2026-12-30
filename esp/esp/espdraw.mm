#import "esp.h"
#import "GameLogic.h"
#import "mahoa.h"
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
static void ESPAppendTextPath(CGMutablePathRef dst, NSString *s, CGRect frame, CGFloat size) {
    if (!dst || !s.length || size <= 0.5f) return;
    if (frame.size.width <= 0.0 || frame.size.height <= 0.0) return;

    // One CTFont per half-point size, kept for the life of the process.
    //
    // This used to call ESPNameTextCTFont on every string, every player, every
    // frame, and that is CTFontCreateWithName every time: a font database lookup
    // plus a font object built from scratch, then released again straight after.
    // At thirty players and two lines each that is three thousand six hundred
    // creations a second, which is where the two second lag came from. The names
    // were not stale, they were simply being computed three seconds behind the
    // boxes, which are the same frame and do not pay this.
    //
    // dynFontSize runs from 4.5 to 10, so half-point steps put the whole range in
    // a dozen entries. Keyed on the rounded value, so a size that lands on the
    // same half point reuses the font and only the metrics differ by a fraction
    // of a point, which is not visible at these sizes.
    CTFontRef font = NULL;
    int fontSlot = -1;
    {
        static CTFontRef s_font[24] = {NULL};
        static CGFloat s_size[24] = {0};
        const int slot = (int)(size * 4.0) - 15;   // 3.75 -> 0, 8.75 -> 20
        if (slot >= 0 && slot < 24) {
            fontSlot = slot;
            if (s_font[slot] && fabs(s_size[slot] - size) < 0.2) {
                font = s_font[slot];
            } else {
                CTFontRef made = ESPNameTextCTFont(size);
                if (made) {
                    if (s_font[slot]) CFRelease(s_font[slot]);
                    s_font[slot] = made;
                    s_size[slot] = size;
                    font = made;
                }
            }
        } else {
            font = ESPNameTextCTFont(size);
        }
    }
    if (!font) return;

    enum { kMaxGlyphs = 48 };
    if (s.length > (NSUInteger)kMaxGlyphs) s = [s substringToIndex:(NSUInteger)kMaxGlyphs];
    const CFIndex n = (CFIndex)s.length;
    if (n <= 0) return;   // font is cached, not owned here

    UniChar ch[kMaxGlyphs];
    [s getCharacters:ch range:NSMakeRange(0, (NSUInteger)n)];

    CGGlyph glyphs[kMaxGlyphs];
    CGSize advances[kMaxGlyphs];
    if (!CTFontGetGlyphsForCharacters(font, ch, glyphs, n)) {
        for (CFIndex i = 0; i < n; i++) {
            CGGlyph g = 0;
            CTFontGetGlyphsForCharacters(font, ch + i, &g, 1);
            glyphs[i] = g;
        }
    }

    const double totalW = CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal,
                                                     glyphs, advances, n);
    if (totalW <= 0.0) return;   // font is cached, not owned here

    const double ascent  = CTFontGetAscent(font);
    const double descent = CTFontGetDescent(font);
    const double dx = frame.origin.x + (frame.size.width - totalW) * 0.5;
    const double dy = frame.origin.y + (frame.size.height + ascent + descent) * 0.5 - descent;

    // Direct-mapped per-(fontSlot, glyph) y-flipped outline cache at (0,0) so
    // CTFontCreatePathForGlyph runs once per unique character size instead of
    // 200+ times per frame in a crowded match.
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
            if (fontSlot >= 0) {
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
        penX += advances[i].width;
    }
    // no CFRelease: the font is owned by the cache above and shared across frames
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
        case 1:   return @"Bare Hands";
        case 2:   return @"M4A1";
        case 4:   return @"AWM";
        case 5:   return @"M1014";
        case 6:   return @"AK47";
        case 7:   return @"UMP";
        case 8:   return @"MP5";
        case 9:   return @"Desert Eagle";
        case 15:  return @"MP40";
        case 16:  return @"Pan";
        case 21:  return @"Kar98k";
        case 28:  return @"XM8";
        case 30:  return @"M60";
        case 41:  return @"M1887";
        case 45:  return @"M82B";
        case 48:  return @"Woodpecker";
        case 50:  return @"MAG-7";
        case 1204:return @"Grenade";
        default:  return [NSString stringWithFormat:@"Gun %d", wid];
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
    // Only read the nickname if something is going to show it.
    //
    // GetNickName is not cheap. It reads a pointer, reads 32 bytes of the name out
    // of the game, allocates an NSString, then strips the icon characters by
    // enumerating composed character sequences over the whole string and trimming
    // it. Three allocations and a Unicode walk, per player, per frame, for a
    // string that the isName gate below discards.
    //
    // The gate is at the NAME section, well below this line, so the read and the
    // strip were both being paid for with the name display off. Both conditions
    // are checked here: isName covers the real name and isEspBot covers the BOT
    // label, which is the only other place Name reaches an output.
    NSString *Name = nil;
    if (isName || isEspBot) Name = GetNickName(PawnObject);
    if (!Name || Name.length == 0) Name = isBot ? @"BOT" : @"Player";

    Vector3 HeadPos; HeadPos.x = headX; HeadPos.y = headY; HeadPos.z = headZ;
    Vector3 HipPos;  HipPos.x = hipX;  HipPos.y = hipY;  HipPos.z = hipZ;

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
        feet.x += g_espCurrentDispDelta.x;
        feet.y += g_espCurrentDispDelta.y;
        feet.z += g_espCurrentDispDelta.z;
    } else if (leftOk) {
        feet = leftAnkle;
        feet.x += g_espCurrentDispDelta.x;
        feet.y += g_espCurrentDispDelta.y;
        feet.z += g_espCurrentDispDelta.z;
    } else if (rightOk) {
        feet = rightAnkle;
        feet.x += g_espCurrentDispDelta.x;
        feet.y += g_espCurrentDispDelta.y;
        feet.z += g_espCurrentDispDelta.z;
    }
    feet.y -= 0.08f;

    // Collision-free world-space stabilization on vertical body span (Head.y - feet.y)
    // and horizontal ankle midpoint relative to Head, eliminating footstep-bob pumping
    // while snapping immediately on crouch/jump/knock stance transitions.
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
        const float rawDx = feet.x - HeadPos.x;
        const float rawDz = feet.z - HeadPos.z;
        const float dtA = (ae.lastT > 0.0) ? (float)(nowA - ae.lastT) : 0.0f;

        if (!ae.valid || dtA <= 0.0f || dtA > 0.12f || fabsf(rawH - ae.bodyH) > 0.28f ||
            fabsf(rawDx - ae.dx) > 0.55f || fabsf(rawDz - ae.dz) > 0.55f) {
            ae.bodyH = rawH;
            ae.dx = rawDx;
            ae.dz = rawDz;
            ae.valid = true;
        } else {
            const float dhRate = fabsf(rawH - ae.bodyH) / fmaxf(dtA, 0.001f);
            const float cutoffH = 12.0f + 5.0f * fminf(dhRate, 8.0f);
            const float aH = 1.0f - expf(-2.0f * 3.14159265f * cutoffH * dtA);
            ae.bodyH += aH * (rawH - ae.bodyH);

            const float cutoffXZ = 24.0f;
            const float aXZ = 1.0f - expf(-2.0f * 3.14159265f * cutoffXZ * dtA);
            ae.dx += aXZ * (rawDx - ae.dx);
            ae.dz += aXZ * (rawDz - ae.dz);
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

    // Mizze _0xEDR2862_.mm parity: only draw box/snapline/name/health when head is
    // actually inside the camera viewport (prevents offscreen snaplines lingering while turning).
    const Vector3 headScreen = WorldToScreenLayer(HeadPos, matrix, matrixVpWidth, matrixVpHeight, layerWidth, layerHeight);
    const bool headOnScreen = std::isfinite(headScreen.x) && std::isfinite(headScreen.y) &&
                              headScreen.z > 0.001f &&
                              headScreen.x >= 0.0f && headScreen.x <= layerWidth &&
                              headScreen.y >= 0.0f && headScreen.y <= layerHeight;
    if (!headOnScreen) return;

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
    const float centerX = (w2sHead.x + w2sFeet.x) * 0.5f;
    float x = centerX - halfW;
    float y = minY;
    if (x + boxWidth < 0.0f || x > layerWidth || y + boxHeight < 0.0f || y > layerHeight) return;

    CGFloat dynFontSize = fmaxf(4.5f, fminf(10.0f, 350.0f / fmaxf(dis, 1.0f)));

    // The health bar's height and its gap off the top of the box, defined here
    // rather than inside the health bar block because two things have to agree on
    // them: the bar itself, and the name plate, which has to sit on exactly the
    // line the bar's top edge is on so the two do not overlap. A literal written
    // twice is a value that gets changed once.
    const CGFloat barW   = fmaxf(0.9f, fminf(2.8f, boxWidth * 0.09f)); // mảnh hơn khi địch ở xa
    const CGFloat barGap = fmaxf(1.0f, fminf(2.5f, boxWidth * 0.08f)); // bám sát mép trái box theo tỷ lệ khoảng cách
    const CGFloat plateGap = 2.0f;     // khoảng cách từ đỉnh box lên đáy card tên

    // Chiều dài thanh máu ở đầy máu, và chiều cao cố định của card tên.
    //
    // Cả hai đặt ở đây vì ba chỗ phải agree: thanh máu dùng nó làm chiều dài,
    // card tên dùng chính chiều dài đó làm bề rộng, và bề cao card phải giữ
    // đúng con số này. Một số viết ở ba nơi là một số sẽ được sửa một lần.
    //
    // barFullLen dài hơn boxWidth một chút. Trước đây nó bằng đúng boxWidth, tức
    // thanh dài y hệt cạnh box và đọc ra như một đường viền dưới thay vì một
    // thanh. Không có nền sau thanh nên kéo dài ra không vỡ gì: chỉ là rect xanh
    // dài thêm.
    const CGFloat barFullLen = boxWidth * 1.18f;

    // Bề cao card tên: CỐ ĐỊNH, không theo khoảng cách.
    //
    // Trước đây plateH = dynFontSize * 0.86 + 4, và dynFontSize là
    // clamp(350/dis, 4.5, 10) — tức bề cao card tăng lên khi đến gần và nhỏ đi
    // khi lùi xa. Đó là điều không mong muốn: cùng một cái tên thì card phải
    // luôn cao bằng nhau, người đọc không phải nhìn xem thẻ nào to thẻ nào nhỏ.
    // Sửa ở đây chứ không sửa chỗ dùng, vì còn hai chỗ nữa phải theo.
    const CGFloat kPlateHeight = 11.0f;

    // ---------------------------------------------------------
    // BONE — bỏ hẳn.
    //
    // Một người là 13 đoạn xương, mỗi đoạn là một CGPathAddLines riêng vì
    // các đoạn không liền nhau. Đó là 13 remote call cho mỗi người, và log
    // 13:32 ghi rõ sub=69 limb=56 calls=67: gần như toàn bộ khung hình là
    // xương. Bỏ xương không chỉ cho đúng ngoại hình, nó cắt số call mà
    // không thay đổi bất cứ thứ gì khác.
    //
    // Sáu lần đọc bộ nhớ lấy khớp tay chân cũng đi cùng, vì chúng chỉ tồn
    // tại cho hình xương. Không có chúng thì khung hình đọc ít đi sáu địa
    // chỉ mỗi người mỗi lần vẽ, ở một vòng lặp đang chạy 30 lần giây.
    // ---------------------------------------------------------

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
                // [FIX LAG]: Cấp khung cố định và căn giữa bằng NO
                textCallback(callbackContext, wname, CGRectMake(wCX - 50.0f, wTY - wIconH - 2, 100.0f, wIconH), [UIColor yellowColor], 6.5f, NO);
            }
        }
    }

    // ---------------------------------------------------------
    // LINE
    // ---------------------------------------------------------
    if (isLine && !g_espCrowdNoLines) {
        CGPoint lineStart = CGPointMake(layerWidth / 2.0f, 35.0f);
        // The line ends on whatever is the topmost part of the target card. With
        // names on, that is the bottom edge of the name plate (which sits on the
        // top edge of the health bar), so the line touches the name instead of
        // stopping at the box and leaving the plate floating above it. With names
        // off there is no plate and the line goes to the box top, as before.
        CGPoint lineEnd = CGPointMake(centerX, isName ? (y - plateGap) : y);

        if (isKnocked) { ESPAddFanRay(buffers->snaplineKnockedPath, lineStart, lineEnd, &buffers->snaplineKnockedFanStarted); buffers->snaplineKnockedDirty = true; }
        else if (isBot) { ESPAddFanRay(buffers->snaplineBotPath, lineStart, lineEnd, &buffers->snaplineBotFanStarted); buffers->snaplineBotDirty = true; }
        else { ESPAddFanRay(buffers->snaplinePath, lineStart, lineEnd, &buffers->snaplineFanStarted); buffers->snaplineDirty = true; }
    }

    // ---------------------------------------------------------
    // BOX
    // ---------------------------------------------------------
    if (isBox) {
        CGRect boxRect = CGRectMake(x, y, boxWidth, boxHeight);
        if (isKnocked) { CGPathAddRect(buffers->boxKnockedPath, NULL, boxRect); buffers->boxKnockedDirty = true; }
        else if (isBot) { CGPathAddRect(buffers->boxBotPath, NULL, boxRect); buffers->boxBotDirty = true; }
        else { CGPathAddRect(buffers->boxPath, NULL, boxRect); buffers->boxDirty = true; }
    }

    // ---------------------------------------------------------
    // NAME PLATE — tên + "[Xm]", chữ trắng trên nền xám.
    //
    // Một plate cho mỗi người, hai path cho cả khung hình: một path chữ cho
    // tất cả tên, một path nền cho tất cả plate. Mỗi path đi qua đúng một
    // lần publish, và số lần đó không nhân với số người — cùng lý do
    // snapline gộp thành một polyline.
    //
    // Vì sao là geometry chứ không phải CATextLayer: cửa sổ host chạy ở
    // alpha 0 (StartESPHost trong esp/hud/DirectOverlay.mm) nên không thứ gì
    // vẽ trong process này được nhìn thấy. Thứ duy nhất ra màn hình là
    // CGPath đưa sang SpringBoard, nên tên phải là path. Cách dựng nét chữ:
    // ESPAppendTextPath ở trên.
    //
    // addText: vẫn được gọi. Nó là lớp trong app nên vô hình, nhưng nó là
    // lớp mà CATextLayer của app từng dùng, và hai cái không vẽ lên cùng
    // một bề mặt: path chỉ đi sang SpringBoard. Bỏ đi là một thay đổi hành
    // vi không ai yêu cầu, nên nó ở lại.
    // ---------------------------------------------------------
    NSString *plateName = nil;
    if (isName && dis <= 100.0f) {
        plateName = (isEspBot && isBot) ? NSSENCRYPT("BOT") : Name;
        if (plateName.length == 0) plateName = nil;
    }
    NSString *plateDis = nil;
    if (isDis) {
        plateDis = [NSString stringWithFormat:NSSENCRYPT("[%dM]"), (int)dis];
        if (plateDis.length == 0) plateDis = nil;
    }

    if (plateName && textCallback) {
        // [FIX LAG]: Xóa sizeWithAttributes, căn giữa bằng cờ NO
        textCallback(callbackContext, plateName, CGRectMake(centerX - 100.0f, y - dynFontSize - 6.0f, 200.0f, dynFontSize + 4.0f), [UIColor yellowColor], dynFontSize, NO);
    }
    if (plateDis && textCallback) {
        // [FIX LAG]: Xóa sizeWithAttributes, căn giữa bằng cờ NO
        textCallback(callbackContext, plateDis, CGRectMake(centerX - 100.0f, y + boxHeight + 2.0f, 200.0f, dynFontSize + 4.0f), [UIColor whiteColor], dynFontSize, NO);
    }

    if (plateName || plateDis) {
        // The name and the distance are set a little under the ESP's own type
        // size. dynFontSize also sizes the health bar and the box, so changing
        // it there would move everything for a request that was only about the
        // text. 0.86 is small enough to read as secondary and large enough to
        // stay legible at the far end where dynFontSize is already at its 4.5
        // floor and the whole tag is three characters.
        // Clamped to fit the fixed card. Without the clamp a close target gets
        // nameSize 8.6 against an 11pt card and the glyphs run out through the
        // bottom, which is the overflow the fixed height would otherwise trade in.
        const CGFloat nameSize = fminf(dynFontSize * 0.86f, kPlateHeight - 4.0f);
        const CGFloat lineH = kPlateHeight;

        // The plate covers the NAME only. The distance is not on it and does not
        // have a background at all, because the distance belongs under the feet
        // and the feet are below the box, so a plate that held both would either
        // have to stretch across the box or sit nowhere useful.
        const CGFloat plateH = plateName ? lineH : 0.0f;

        // The name plate's bottom edge is exactly the top edge of the health bar,
        // which is y - barGap - barH. That is the answer to "sit on the top edge
        // of the box without covering the health bar": barGap + barH is precisely
        // the part the bar already occupies, so leaving it clear is not a gap and
        // not an overlap. Both places read the same barGap and barH, so the
        // number cannot drift away from the bar.
        const CGFloat plateBottom = y - plateGap;

        // Width is barFullLen -- the health bar's full length, not its health-
        // scaled fill and not boxWidth -- so the card sits exactly as wide as the
        // bar it belongs to. Both are centred on centerX now. The bar used to be
        // anchored at the box's left edge (x) while being 18% longer than the box,
        // so its centre sat 0.09*boxWidth to the right of the box centre and the
        // plate, which followed the bar's centre, was visibly off to the right.
        //
        // The charsW floor stays. It is not a contradiction of "as wide as the
        // bar": at range the bar is a few points long and a name cannot be drawn
        // inside that at any point size, so the card grows only when the name
        // genuinely does not fit and never shrinks below the bar. Estimated from
        // the character count rather than a measured advance, because measuring
        // means laying the string out first and the card has to exist before the
        // glyphs go in.
        const CGFloat charsW = (CGFloat)plateName.length * nameSize * 0.62f + 8.0f;
        const CGFloat plateW = (barFullLen > charsW) ? barFullLen : charsW;
        const CGRect plate = CGRectMake(centerX - plateW * 0.5f,
                                        plateBottom - plateH, plateW, plateH);

        // CGPathAddRect, not CGPathAddEllipseInRect: four distinct corners is
        // what the SpringBoard decoder batches into the shared CGPathAddRects,
        // so every plate in a frame is still one call.
        //
        // Only when there is a name. The plate is the name's background, so
        // switching the name pref off has to take the background with it, and a
        // plate drawn for a player who has no name would be a grey bar over
        // nothing.
        if (plateName && buffers->nameBgPath) {
            CGPathAddRect(buffers->nameBgPath, NULL, plate);
        }

        // The name sits inside its plate. The distance does not: it goes under
        // the feet, y + boxHeight, clear of the box outline, and it has no
        // background because there is no plate there. Same font, same size and
        // the same centring as the CATextLayer path above, so neither line jumps
        // position when the other is switched off.
        if (plateName) {
            ESPAppendTextPath(buffers->nameTextPath, plateName,
                              CGRectMake(plate.origin.x, plate.origin.y,
                                         plate.size.width, lineH), nameSize);
        }
        if (plateDis) {
            const CGFloat disW = (CGFloat)plateDis.length * nameSize * 0.62f + 8.0f;
            ESPAppendTextPath(buffers->nameTextPath, plateDis,
                              CGRectMake(centerX - disW * 0.5f, y + boxHeight + 2.0f,
                                         disW, lineH), nameSize);
        }
        buffers->nameTextDirty = true;
    }

    // ---------------------------------------------------------
    // THANH MÁU — dọc bên trái khung địch, bản to rõ nét (Mizze _0xEDR2862_.mm).
    // ---------------------------------------------------------
    if (isHealth && validMaxHP) {
        float healthRatio = Clamp01f((float)CurHP / (float)MaxHP);
        const CGFloat barFillH = boxHeight * healthRatio;
        const CGFloat barLeft = x - barGap - barW;
        const CGFloat barTop = y + (boxHeight - barFillH);

        if (barFillH >= 0.5f) {
            CGPathAddRect(buffers->hpFillGreenPath, NULL,
                          CGRectMake(barLeft, barTop, barW, barFillH));
            buffers->hpFillGreenDirty = true;
        }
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
