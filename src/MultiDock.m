// MultiDock 2.0.2 - swipeable multi-page dock for Nyxian's SpringBoard (ElleKit / TweakInject).
//
//  * Any number of dock pages (4 icons per page), set from Tweak Settings (PreferenceLoader entry).
//  * Pages exist even when earlier pages are not full (empty slots / gaps allowed).
//  * Reducing the page count moves icons from removed pages back to the home screen.
//  * Smooth paged scrolling with page dots + hard snap after decelerate / layout.
//  * Crash guard: auto-disables if SpringBoard crashes shortly after launch.
//
// 2.0.2 fixes: residual offset that left only 3 icons visible on a page,
//              tighter pitch tolerance, stronger page locking.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

#define kPerPage 4
#define kDomain  @"com.ganbi.multidock"
#define kNotify  "com.ganbi.multidock/prefs"
#define kLockName @"multidock-2.lock"
#define kMarkName @"multidock-2.reported"
#define kMaxPages 200

typedef struct { uint16_t columns; uint16_t rows; } NXGridSize;

static const void *kSVKey  = &kSVKey;
static const void *kDelKey = &kDelKey;
static const void *kPCKey  = &kPCKey;

// ---------- settings (live) ----------
static NSInteger gPages = 2;
static BOOL gEnabled = YES, gGaps = YES, gDots = YES;
static NSString *gPrefSrc = @"(defaults, no prefs file found)";
static NSString *gLastSig = @"";

static NSUInteger effPages(void) { return gEnabled ? (NSUInteger)MAX(1, MIN(gPages, (NSInteger)kMaxPages)) : 1; }
static NSUInteger capacity(void) { return effPages() * kPerPage; }

// ---------- log / status ----------
static NSMutableString *LOGS;
static BOOL gFixed = NO, gScheduled = NO, gApplying = NO;
static int gForcedSpacing = 0, gFixCount = 0;
static BOOL gHook[8];
static IMP gOrigCols, gOrigSize;
static SEL gColsSEL, gSizeSEL;
static CGFloat gIconW = 64;
static __weak UIView *gDock;

static void lg(NSString *f, ...) NS_FORMAT_FUNCTION(1, 2);
static void lg(NSString *f, ...) {
    va_list a; va_start(a, f);
    NSString *s = [[NSString alloc] initWithFormat:f arguments:a];
    va_end(a);
    if (!LOGS) LOGS = [NSMutableString new];
    [LOGS appendFormat:@"%@\n", s];
}

// ---------- runtime helpers ----------
static id getObj(id o, NSString *sel) {
    if (!o) return nil;
    SEL s = NSSelectorFromString(sel);
    if (![o respondsToSelector:s]) return nil;
    NSMethodSignature *sg = [o methodSignatureForSelector:s];
    if (!sg || sg.numberOfArguments != 2 || sg.methodReturnType[0] != '@') return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(o, s); } @catch (id e) { return nil; }
}
static CGRect getRect(id o, NSString *sel, CGRect fb) {
    SEL s = NSSelectorFromString(sel);
    if (!o || ![o respondsToSelector:s]) return fb;
    return ((CGRect (*)(id, SEL))objc_msgSend)(o, s);
}
static CGSize getSize(id o, NSString *sel, CGSize fb) {
    SEL s = NSSelectorFromString(sel);
    if (!o || ![o respondsToSelector:s]) return fb;
    return ((CGSize (*)(id, SEL))objc_msgSend)(o, s);
}
static UIEdgeInsets getInsets(id o, NSString *sel, UIEdgeInsets fb) {
    SEL s = NSSelectorFromString(sel);
    if (!o || ![o respondsToSelector:s]) return fb;
    return ((UIEdgeInsets (*)(id, SEL))objc_msgSend)(o, s);
}
static NSUInteger getUInt(id o, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!o || ![o respondsToSelector:s]) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(o, s);
}
static NSInteger getInt(id o, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!o || ![o respondsToSelector:s]) return 0;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(o, s);
}

static NSString *docsDir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"]; }

static void writeAll(NSString *name, NSString *s) {
    NSMutableArray *paths = [NSMutableArray arrayWithObjects:
        [docsDir() stringByAppendingPathComponent:name],
        [NSTemporaryDirectory() stringByAppendingPathComponent:name], nil];
    NSString *hd = NSHomeDirectory();
    NSRange r = [hd rangeOfString:@"/Library/Boot/"];
    if (r.location != NSNotFound) [paths addObject:[[[hd substringToIndex:r.location] stringByAppendingString:@"/Documents/"] stringByAppendingString:name]];
    for (NSString *p in paths) [s writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// ---------- reading Tweak Settings (PreferenceLoader) values ----------
static NSArray *prefPaths(void) {
    NSString *fn = [kDomain stringByAppendingString:@".plist"];
    NSMutableArray *a = [NSMutableArray array];
    [a addObject:[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences"] stringByAppendingPathComponent:fn]];
    for (NSString *base in @[NSBundle.mainBundle.executablePath ?: @"", NSHomeDirectory()]) {
        NSRange r = [base rangeOfString:@"/Library/Boot/"];
        if (r.location == NSNotFound) continue;
        NSString *boot = [base substringToIndex:r.location + 14];
        NSString *root = [boot stringByAppendingString:@"org.emexlabs.procursus.jailed.root/Documents/rootfs"];
        [a addObject:[NSString stringWithFormat:@"%@/var/mobile/Library/Preferences/%@", root, fn]];
        [a addObject:[NSString stringWithFormat:@"%@/opt/procursus/var/mobile/Library/Preferences/%@", root, fn]];
    }
    return a;
}

static NSDictionary *readPrefs(void) {
    NSDictionary *best = nil; NSDate *bestD = nil;
    for (NSString *p in prefPaths()) {
        NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:p error:nil];
        if (!at) continue;
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (!d) continue;
        NSDate *m = at.fileModificationDate;
        if (!bestD || [m compare:bestD] == NSOrderedDescending) { best = d; bestD = m; gPrefSrc = p; }
    }
    if (!best) {
        NSDictionary *d = [[[NSUserDefaults alloc] initWithSuiteName:kDomain] dictionaryRepresentation];
        if (d[@"pages"] || d[@"customPages"] || d[@"enabled"] || d[@"allowGaps"] || d[@"showDots"]) { best = d; gPrefSrc = @"NSUserDefaults"; }
    }
    return best;
}

static BOOL boolFrom(id v, BOOL def) { return v ? [v boolValue] : def; }

// returns YES if effective settings changed
static BOOL loadPrefs(void) {
    NSDictionary *d = readPrefs();
    NSInteger pages = 2;
    BOOL en = YES, gaps = YES, dots = YES;
    if (d) {
        en = boolFrom(d[@"enabled"], YES);
        if (d[@"pages"]) pages = [d[@"pages"] integerValue];
        NSInteger custom = d[@"customPages"] ? [d[@"customPages"] integerValue] : 0;
        if (custom > 0) pages = custom;
        gaps = boolFrom(d[@"allowGaps"], YES);
        dots = boolFrom(d[@"showDots"], YES);
    }
    pages = MAX(1, MIN(pages, (NSInteger)kMaxPages));
    NSString *sig = [NSString stringWithFormat:@"%d|%ld|%d|%d", en, (long)pages, gaps, dots];
    if ([sig isEqualToString:gLastSig]) return NO;
    gLastSig = sig;
    gEnabled = en; gPages = pages; gGaps = gaps; gDots = dots;
    lg(@"prefs: enabled=%d pages=%ld gaps=%d dots=%d src=%@", en, (long)pages, gaps, dots, gPrefSrc);
    return YES;
}

// ---------- scroll delegate: snap to whole pages + page dots ----------
@interface NXDockDelegate : NSObject <UIScrollViewDelegate>
@property (nonatomic, assign) CGFloat step;
@property (nonatomic, weak) UIPageControl *pc;
@end
@implementation NXDockDelegate
- (void)scrollViewWillEndDragging:(UIScrollView *)sv withVelocity:(CGPoint)v targetContentOffset:(inout CGPoint *)t {
    CGFloat step = self.step;
    if (step < 1) return;
    CGFloat maxX = MAX(0, sv.contentSize.width - sv.bounds.size.width);
    CGFloat idx = sv.contentOffset.x / step;
    CGFloat page;
    // lower velocity threshold + slightly tighter rounding so pages lock more reliably
    if (v.x > 0.12)      page = ceil(idx - 0.01);
    else if (v.x < -0.12) page = floor(idx + 0.01);
    else                  page = round(idx);
    // never skip more than one page per flick
    CGFloat cur = round(sv.contentOffset.x / step);
    page = MIN(MAX(page, cur - 1), cur + 1);
    t->x = MIN(MAX(page * step, 0), maxX);
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)sv {
    // hard-snap after momentum ends (fixes residual offset that left 3 icons visible)
    CGFloat step = self.step;
    if (step < 1) return;
    CGFloat maxX = MAX(0, sv.contentSize.width - sv.bounds.size.width);
    CGFloat nearest = round(sv.contentOffset.x / step) * step;
    nearest = MIN(MAX(nearest, 0), maxX);
    if (fabs(sv.contentOffset.x - nearest) > 0.5) {
        [sv setContentOffset:CGPointMake(nearest, 0) animated:YES];
    }
}
- (void)scrollViewDidScroll:(UIScrollView *)sv {
    UIPageControl *pc = self.pc;
    if (!pc || self.step < 1) return;
    NSInteger p = (NSInteger)llround(sv.contentOffset.x / self.step);
    p = MAX(0, MIN(p, pc.numberOfPages - 1));
    if (pc.currentPage != p) pc.currentPage = p;
}
@end

// ---------- model-level work: capacity, gaps, evacuation ----------
static void setGridSize(id model, NSUInteger cols) {
    SEL sg = NSSelectorFromString(@"setGridSize:");
    if (![model respondsToSelector:sg]) return;
    NXGridSize gs = { (uint16_t)MIN(cols, (NSUInteger)65535), 1 };
    ((void (*)(id, SEL, NXGridSize))objc_msgSend)(model, sg, gs);
}

static UIViewController *homeVC(UIView *v) {
    UIResponder *r = v;
    while (r) {
        if ([r isKindOfClass:UIViewController.class]) {
            UIViewController *vc = (UIViewController *)r;
            while (vc) {
                if ([NSStringFromClass(vc.class) rangeOfString:@"NXHomeScreen"].location != NSNotFound) return vc;
                vc = vc.parentViewController;
            }
            return nil;
        }
        r = r.nextResponder;
    }
    return nil;
}

// move icons sitting in slots >= cap from the dock back to the home screen
static void evacuate(UIView *dv, id model, NSUInteger cap) {
    NSArray *icons = getObj(model, @"icons");
    if (![icons isKindOfClass:NSArray.class] || !icons.count) return;
    id gci = getObj(model, @"gridCellInfo");
    SEL gs = NSSelectorFromString(@"gridCellIndexForIconWithIdentifier:gridCellInfo:");
    NSMutableArray *over = [NSMutableArray array];
    NSUInteger i = 0;
    for (id ic in icons) {
        NSUInteger idx = i++;
        NSString *uid = getObj(ic, @"uniqueIdentifier");
        if (gci && uid && [model respondsToSelector:gs]) {
            NSUInteger g = ((NSUInteger (*)(id, SEL, id, id))objc_msgSend)(model, gs, uid, gci);
            if (g != NSNotFound && g < 100000) idx = g;
        }
        if (idx >= cap) [over addObject:ic];
    }
    if (!over.count) return;

    UIView *p = dv;
    while (p && ![NSStringFromClass(p.class) isEqualToString:@"SBRootFolderView"]) p = p.superview;
    id folder = getObj(p, @"folder");
    SEL rm = NSSelectorFromString(@"removeIcons:");
    SEL ad = NSSelectorFromString(@"addIcons:");
    if (!folder || ![folder respondsToSelector:ad] || ![model respondsToSelector:rm]) {
        lg(@"evacuate: API missing (folder=%d)", folder != nil);
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(model, rm, over);
    ((void (*)(id, SEL, id))objc_msgSend)(folder, ad, over);
    UIViewController *hv = homeVC(dv);
    SEL sv = NSSelectorFromString(@"saveIconStateNow");
    if (hv && [hv respondsToSelector:sv]) ((void (*)(id, SEL))objc_msgSend)(hv, sv);
    lg(@"evacuated %lu icon(s) from removed dock pages to the home screen", (unsigned long)over.count);
}

static void applyModel(UIView *dv) {
    UIView *lv = getObj(dv, @"dockListView");
    id model = getObj(lv, @"model");
    if (!model) return;
    NSUInteger cap = capacity();
    NSUInteger cur = getUInt(model, @"maxNumberOfIcons");
    if (cur != cap) {
        if (cap < cur) evacuate(dv, model, cap);
        setGridSize(model, cap);
        lg(@"dock capacity %lu -> %lu", (unsigned long)cur, (unsigned long)cap);
    }
    SEL sb = NSSelectorFromString(@"setFixedIconLocationBehavior:");
    if ([model respondsToSelector:sb]) {
        NSInteger want = gGaps ? 1 : 0;
        if (getInt(model, @"fixedIconLocationBehavior") != want) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(model, sb, want);
            lg(@"fixedIconLocationBehavior -> %ld", (long)want);
        }
    }
}

static void scheduleApply(UIView *dv) {
    if (gApplying) return;
    gApplying = YES;
    __weak UIView *w = dv;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *d = w;
        @try { if (d) { applyModel(d); [d setNeedsLayout]; } } @catch (id e) { lg(@"applyModel exception"); }
        gApplying = NO;
    });
}

// ---------- view-level work: scroll container, geometry, dots ----------
static void nxFix(UIView *dv) {
    gDock = dv;
    UIView *lv = getObj(dv, @"dockListView");
    if (!lv || !lv.superview) return;

    CGRect base = getRect(dv, @"dockListViewFrame", CGRectZero);
    if (base.size.width < 200 || base.size.height < 40) return;

    UIEdgeInsets ins = UIEdgeInsetsMake(0, 33, 0, 33);
    id lay = getObj(lv, @"layout");
    id cfg = getObj(lay, @"layoutConfiguration");
    if (cfg) ins = getInsets(cfg, @"portraitLayoutInsets", ins);
    CGFloat iconW = getSize(lv, @"iconImageSize", CGSizeMake(64, 64)).width;
    if (iconW < 20 || iconW > 120) iconW = 64;
    gIconW = iconW;
    CGFloat pageW = base.size.width, h = base.size.height;
    CGFloat sp4 = (pageW - ins.left - ins.right - kPerPage * iconW) / (kPerPage - 1);
    if (sp4 < 0 || sp4 > 100) return;
    CGFloat step = kPerPage * (iconW + sp4);
    NSUInteger pages = effPages();
    CGFloat W = pageW + (pages - 1) * step;

    id model = getObj(lv, @"model");
    BOOL needApply = model && (getUInt(model, @"maxNumberOfIcons") != capacity() ||
                               (getInt(model, @"fixedIconLocationBehavior") != 0) != gGaps);
    if (needApply) scheduleApply(dv);

    UIScrollView *sv = objc_getAssociatedObject(dv, kSVKey);
    if (!sv) {
        UIView *orig = lv.superview;
        sv = [[UIScrollView alloc] initWithFrame:base];
        sv.backgroundColor = nil;
        sv.showsHorizontalScrollIndicator = NO;
        sv.showsVerticalScrollIndicator = NO;
        sv.alwaysBounceHorizontal = YES;
        sv.alwaysBounceVertical = NO;
        sv.scrollsToTop = NO;
        sv.delaysContentTouches = NO;
        sv.canCancelContentTouches = YES;
        sv.decelerationRate = UIScrollViewDecelerationRateFast;
        sv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        NXDockDelegate *d = [NXDockDelegate new];
        sv.delegate = d;
        objc_setAssociatedObject(dv, kDelKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSUInteger idx = [orig.subviews indexOfObject:lv];
        [orig insertSubview:sv atIndex:(idx == NSNotFound ? orig.subviews.count : idx)];
        [sv addSubview:lv];
        objc_setAssociatedObject(dv, kSVKey, sv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        UIPageControl *pc = [UIPageControl new];
        pc.userInteractionEnabled = NO;
        pc.hidesForSinglePage = YES;
        pc.pageIndicatorTintColor = [UIColor colorWithWhite:1 alpha:0.35];
        pc.currentPageIndicatorTintColor = [UIColor colorWithWhite:1 alpha:0.95];
        [dv addSubview:pc];
        objc_setAssociatedObject(dv, kPCKey, pc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        d.pc = pc;
        lg(@"wrapped dock list in scroll view");
    }
    if (lv.superview != sv) [sv addSubview:lv];

    if (!CGRectEqualToRect(sv.frame, base)) sv.frame = base;
    CGRect want = CGRectMake(0, 0, W, h);
    if (!CGRectEqualToRect(lv.frame, want)) lv.frame = want;
    if (!CGSizeEqualToSize(sv.contentSize, want.size)) sv.contentSize = want.size;

    CGFloat maxX = MAX(0, W - pageW);
    // hard-snap to nearest page on every layout pass (prevents the "3 icons visible" state)
    CGFloat nearest = round(sv.contentOffset.x / MAX(step, 1.0)) * step;
    nearest = MIN(MAX(nearest, 0), maxX);
    if (fabs(sv.contentOffset.x - nearest) > 0.5) {
        [sv setContentOffset:CGPointMake(nearest, 0) animated:NO];
    } else if (sv.contentOffset.x > maxX + 0.5) {
        [sv setContentOffset:CGPointMake(maxX, 0) animated:NO];
    }

    NXDockDelegate *dl = (NXDockDelegate *)sv.delegate;
    dl.step = step;
    [lv layoutIfNeeded];

    UIPageControl *pc = objc_getAssociatedObject(dv, kPCKey);
    if (pc) {
        pc.numberOfPages = (NSInteger)pages;
        pc.hidden = !(gDots && pages > 1 && pages <= 24);
        [pc sizeToFit];
        pc.center = CGPointMake(dv.bounds.size.width / 2, base.origin.y + h - 11);
        NSInteger p = (NSInteger)llround(sv.contentOffset.x / MAX(step, 1));
        pc.currentPage = MAX(0, MIN(p, (NSInteger)pages - 1));
        [dv bringSubviewToFront:pc];
    }

    // verify icon pitch matches the stock look; force horizontal spacing if the engine disagrees
    NSMutableArray *xs = [NSMutableArray array];
    for (UIView *s in lv.subviews)
        if ([NSStringFromClass(s.class) isEqualToString:@"SBIconView"]) [xs addObject:@(s.frame.origin.x)];
    [xs sortUsingSelector:@selector(compare:)];
    if (xs.count >= 2) {
        CGFloat pitch = [xs[1] doubleValue] - [xs[0] doubleValue];
        CGFloat expected = iconW + sp4;
        if (fabs(pitch - expected) > 1.5) {   // tighter tolerance
            SEL ss = NSSelectorFromString(@"setIconSpacing:");
            if ([lv respondsToSelector:ss]) {
                CGSize cur = getSize(lv, @"iconSpacing", CGSizeMake(-123, 30.667));
                ((void (*)(id, SEL, CGSize))objc_msgSend)(lv, ss, CGSizeMake(sp4, cur.height));
                [lv setNeedsLayout];
                [lv layoutIfNeeded];
                gForcedSpacing++;
            }
        }
    }
    gFixed = YES;
    gFixCount++;

    if (!gScheduled) {
        gScheduled = YES;
        __weak UIView *wdv = dv;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            UIView *dv2 = wdv;
            if (!dv2) return;
            UIScrollView *s2 = objc_getAssociatedObject(dv2, kSVKey);
            UIView *lv2 = getObj(dv2, @"dockListView");
            id m2 = getObj(lv2, @"model");
            NSMutableArray *px = [NSMutableArray array];
            for (UIView *s in lv2.subviews)
                if ([NSStringFromClass(s.class) isEqualToString:@"SBIconView"]) [px addObject:@(s.frame.origin.x)];
            [px sortUsingSelector:@selector(compare:)];
            lg(@"MultiDock 2.0.2 status: fixes=%d forcedSpacing=%d", gFixCount, gForcedSpacing);
            lg(@"pages=%lu capacity=%lu model.max=%lu icons=%lu fixedBehavior=%ld", (unsigned long)effPages(), (unsigned long)capacity(),
               (unsigned long)getUInt(m2, @"maxNumberOfIcons"), (unsigned long)getUInt(m2, @"numberOfIcons"), (long)getInt(m2, @"fixedIconLocationBehavior"));
            lg(@"scroll frame=%@ content=%@ listFrame=%@", NSStringFromCGRect(s2.frame), NSStringFromCGSize(s2.contentSize), NSStringFromCGRect(lv2.frame));
            lg(@"icon x positions: %@", px);
            lg(@"prefs source: %@", gPrefSrc);
            NSString *out = [LOGS copy];
            writeAll(@"multidock-status.txt", out);
            NSString *mark = [docsDir() stringByAppendingPathComponent:kMarkName];
            if (![NSFileManager.defaultManager fileExistsAtPath:mark]) {
                [@"1" writeToFile:mark atomically:YES encoding:NSUTF8StringEncoding error:nil];
                UIPasteboard.generalPasteboard.string = out;
                UILabel *l = [UILabel new];
                l.text = @"  MultiDock active (status copied to clipboard)  ";
                l.textColor = UIColor.whiteColor;
                l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
                l.font = [UIFont boldSystemFontOfSize:13];
                l.layer.cornerRadius = 10; l.clipsToBounds = YES;
                [l sizeToFit];
                UIView *host = dv2.window ?: dv2.superview;
                l.frame = CGRectMake((host.bounds.size.width - l.bounds.size.width - 8) / 2, 60, l.bounds.size.width + 8, 30);
                [host addSubview:l];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
            }
        });
    }
}

// ---------- hooks ----------
static BOOL replaceCap(NSString *cls, NSString *sel, int nargs) {
    Class c = NSClassFromString(cls);
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, NSSelectorFromString(sel));
    if (!m) return NO;
    IMP imp = (nargs == 0)
        ? imp_implementationWithBlock(^NSUInteger(id s_) { return capacity(); })
        : imp_implementationWithBlock(^NSUInteger(id s_, id a_) { return capacity(); });
    method_setImplementation(m, imp);
    lg(@"hooked %@ %@", cls, sel);
    return YES;
}

static BOOL hookCols(void) {
    Class c = NSClassFromString(@"SBIconListGridLayoutConfiguration");
    if (!c) return NO;
    SEL s = NSSelectorFromString(@"numberOfPortraitColumns");
    Method m = class_getInstanceMethod(c, s);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    gOrigCols = orig; gColsSEL = s;
    SEL rs = NSSelectorFromString(@"numberOfPortraitRows");
    method_setImplementation(m, imp_implementationWithBlock(^NSUInteger(id self_) {
        NSUInteger n = ((NSUInteger (*)(id, SEL))orig)(self_, s);
        if (n == kPerPage && [self_ respondsToSelector:rs]) {
            NSUInteger r = ((NSUInteger (*)(id, SEL))objc_msgSend)(self_, rs);
            if (r == 1) return capacity();
        }
        return n;
    }));
    lg(@"hooked SBIconListGridLayoutConfiguration numberOfPortraitColumns");
    return YES;
}

// A dock layout configuration is the one that has 1 row and (originally) 4 columns.
static BOOL isDockConfig(id cfg) {
    if (!cfg || !gOrigCols) return NO;
    NSUInteger oc = ((NSUInteger (*)(id, SEL))gOrigCols)(cfg, gColsSEL);
    return oc == kPerPage && getUInt(cfg, @"numberOfPortraitRows") == 1;
}
static CGSize origListSize(id cfg) {
    if (gOrigSize) return ((CGSize (*)(id, SEL))gOrigSize)(cfg, gSizeSEL);
    return getSize(cfg, @"portraitListSizeForIconSpacingCalculation", CGSizeZero);
}
// stock horizontal gap between dock icons for a single 4-icon page
static CGFloat dockSp4(id cfg, CGFloat pageW) {
    UIEdgeInsets ins = getInsets(cfg, @"portraitLayoutInsets", UIEdgeInsetsMake(0, 33, 0, 33));
    return (pageW - ins.left - ins.right - kPerPage * gIconW) / (kPerPage - 1);
}

// The engine computes icon spacing from a FIXED page-sized list width. With more than 4 columns that gives
// negative spacing (overlapping icons), so tell it the real, wider list width and the right gap.
static BOOL hookSpacing(void) {
    if (!gOrigCols) return NO;
    Class cc = NSClassFromString(@"SBIconListGridLayoutConfiguration");
    Class lc = NSClassFromString(@"SBIconListFlowExtendedLayout");
    if (!cc || !lc) return NO;

    SEL zs = NSSelectorFromString(@"portraitListSizeForIconSpacingCalculation");
    Method zm = class_getInstanceMethod(cc, zs);
    SEL ss = NSSelectorFromString(@"iconSpacingForOrientation:");
    Method sm = class_getInstanceMethod(lc, ss);
    if (!zm || !sm) return NO;

    IMP zorig = method_getImplementation(zm);
    gOrigSize = zorig; gSizeSEL = zs;
    method_setImplementation(zm, imp_implementationWithBlock(^CGSize(id self_) {
        CGSize sz = ((CGSize (*)(id, SEL))zorig)(self_, zs);
        if (effPages() > 1 && sz.width > 200 && isDockConfig(self_)) {
            CGFloat step = kPerPage * (gIconW + dockSp4(self_, sz.width));
            sz.width += (effPages() - 1) * step;
        }
        return sz;
    }));

    IMP sorig = method_getImplementation(sm);
    method_setImplementation(sm, imp_implementationWithBlock(^CGSize(id self_, NSInteger o) {
        CGSize sp = ((CGSize (*)(id, SEL, NSInteger))sorig)(self_, ss, o);
        if (effPages() > 1 && o != 3 && o != 4) {
            id cfg = getObj(self_, @"layoutConfiguration");
            if (isDockConfig(cfg)) {
                CGSize base = origListSize(cfg);
                if (base.width > 200) sp.width = dockSp4(cfg, base.width);
            }
        }
        return sp;
    }));
    lg(@"hooked dock icon spacing");
    return YES;
}

static BOOL hookDockLayout(void) {
    Class c = NSClassFromString(@"SBDockView");
    if (!c) return NO;
    SEL s = NSSelectorFromString(@"layoutSubviews");
    Method m = class_getInstanceMethod(c, s);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(UIView *self_) {
        ((void (*)(id, SEL))orig)(self_, s);
        @try { nxFix(self_); } @catch (id e) {}
    }));
    lg(@"hooked SBDockView layoutSubviews");
    return YES;
}

static void tryInstall(void) {
    if (!gHook[0]) gHook[0] = replaceCap(@"SBHIconModel", @"maxIconCountForDock", 0);
    if (!gHook[1]) gHook[1] = replaceCap(@"SBHIconModel", @"maxIconCountForDockForIconStateUnarchiver:", 1);
    if (!gHook[2]) gHook[2] = replaceCap(@"SBHIconManager", @"maxIconCountForDock", 0);
    if (!gHook[3]) gHook[3] = replaceCap(@"SBHIconManager", @"maxIconCountForDockForIconModel:", 1);
    if (!gHook[4]) gHook[4] = hookCols();
    if (!gHook[5]) gHook[5] = hookDockLayout();
    if (!gHook[6]) gHook[6] = hookSpacing();
}

static BOOL allHooked(void) {
    for (int i = 0; i < 7; i++) if (!gHook[i]) return NO;
    return YES;
}

static void retry(int n) {
    tryInstall();
    if (allHooked() || n >= 80) {
        if (!allHooked()) lg(@"gave up; hooks: %d%d%d%d%d%d%d", gHook[0], gHook[1], gHook[2], gHook[3], gHook[4], gHook[5], gHook[6]);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ retry(n + 1); });
}

// ---------- live settings: Darwin notification + light polling ----------
static void onPrefsMaybeChanged(void) {
    if (loadPrefs()) {
        UIView *dv = gDock;
        if (dv) { scheduleApply(dv); [dv setNeedsLayout]; }
    }
}

static void pollPrefs(void) {
    onPrefsMaybeChanged();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ pollPrefs(); });
}

__attribute__((constructor)) static void init(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![bid isEqualToString:@"com.apple.springboard"] && ![NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) return;

    // crash guard: if a previous launch died within the first seconds, stay disabled
    NSString *lock = [docsDir() stringByAppendingPathComponent:kLockName];
    if ([NSFileManager.defaultManager fileExistsAtPath:lock]) return;
    [@"1" writeToFile:lock atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:lock error:nil];
    });

    loadPrefs();               // capacity must be known before the dock model is created
    tryInstall();
    dispatch_async(dispatch_get_main_queue(), ^{
        retry(0);
        int token = 0;
        notify_register_dispatch(kNotify, &token, dispatch_get_main_queue(), ^(int t) { onPrefsMaybeChanged(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ pollPrefs(); });
    });

    // if the dock never got fixed, leave a status file (and report once)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (gFixed) return;
        lg(@"dock was NOT fixed after 30s. hooks: %d%d%d%d%d%d%d", gHook[0], gHook[1], gHook[2], gHook[3], gHook[4], gHook[5], gHook[6]);
        NSString *out = [LOGS copy];
        writeAll(@"multidock-status.txt", out);
        NSString *mark = [docsDir() stringByAppendingPathComponent:kMarkName];
        if (![NSFileManager.defaultManager fileExistsAtPath:mark]) {
            [@"1" writeToFile:mark atomically:YES encoding:NSUTF8StringEncoding error:nil];
            UIPasteboard.generalPasteboard.string = out;
        }
    });
}
