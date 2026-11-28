/****************************************************************************
 Copyright (c) 2020-2022 Xiamen Yaji Software Co., Ltd.

 http://www.cocos.com

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated engine source code (the "Software"), a limited,
 worldwide, royalty-free, non-assignable, revocable and non-exclusive license
 to use Cocos Creator solely to develop games on your target platforms. You shall
 not use Cocos Creator software for developing other software or tools that's
 used for developing games. You are not granted to publish, distribute,
 sublicense, and/or sell copies of Cocos Creator.

 The software or tools in this License Agreement are licensed, not sold.
 Xiamen Yaji Software Co., Ltd. reserves all rights not expressly granted to you.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 THE SOFTWARE.
****************************************************************************/

#import "View.h"
#import <AppKit/NSEvent.h>
#import <AppKit/NSGestureRecognizer.h>
#import <AppKit/NSScreen.h>
#import <AppKit/NSTouch.h>
#import <QuartzCore/QuartzCore.h>
#import "KeyCodeHelper.h"
#import "application/ApplicationManager.h"
#import "cocos/bindings/event/EventDispatcher.h"
#import "platform/mac/AppDelegate.h"
#import "platform/mac/modules/SystemWindow.h"
#import "platform/mac/modules/SystemWindowManager.h"

#include "SDL2/SDL.h"

static int MetalViewEventWatch(void* userData, SDL_Event*event) {
    if (event->type == SDL_WINDOWEVENT && event->window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
        @autoreleasepool {
            auto *view = (__bridge View *)userData;
            if ([view getWindowId] == event->window.windowID) {
                [view viewDidChangeBackingProperties];
            }
        }
    }
    return 0;
}

/**
 * The fingers on a touch screen. macOS gives a direct touch only to a gesture recognizer. A view that reads the mouse
 * gets AppKit's emulation instead, where touching and moving at once is a trackpad scroll, so a drag that starts
 * straight away never reaches the game. The first finger is the left mouse button, as SDL makes a touch on Windows:
 * the pointer moves to where it lands, presses, drags and lifts. Other fingers are left out. Once this has begun, AppKit
 * sends the view no emulated mouse events for the touch; a mouse or trackpad reaches the view as before.
 */
@interface ViewTouchRecognizer : NSGestureRecognizer
@end

@implementation ViewTouchRecognizer {
    id _finger;
    NSPoint _point;
}

- (instancetype)init {
    if (self = [super initWithTarget:nil action:nil]) {
        self.allowedTouchTypes = NSTouchTypeMaskDirect;
        self.delaysPrimaryMouseButtonEvents = YES;
        self.delaysSecondaryMouseButtonEvents = YES;
    }
    return self;
}

- (void)dealloc {
    [_finger release];
    [super dealloc];
}

/** Sends the finger's point as the left button, in SDL's mouse coordinates: points from the view's top left. */
- (void)sendMouse:(cc::MouseEvent::Type)type at:(NSPoint)point {
    View *view = (View *)self.view;
    cc::MouseEvent mouse;
    mouse.type = type;
    mouse.windowId = [view getWindowId];
    mouse.x = static_cast<float>(point.x);
    mouse.y = static_cast<float>(view.bounds.size.height - point.y);
    mouse.xDelta = static_cast<float>(point.x - _point.x);
    mouse.yDelta = static_cast<float>(_point.y - point.y);
    _point = point;
    cc::events::Mouse::broadcast(mouse);
}

- (NSTouch *)fingerIn:(NSEvent *)event phase:(NSTouchPhase)phase {
    for (NSTouch *touch in [event touchesMatchingPhase:phase inView:self.view]) {
        if ([touch.identity isEqual:_finger]) return touch;
    }
    return nil;
}

/** Lifts the finger at its last point. The mouse has no cancel, so a touch the system cancels lifts there too. */
- (void)lift {
    if (!_finger) return;
    [self sendMouse:cc::MouseEvent::Type::UP at:_point];
    [_finger release];
    _finger = nil;
}

- (void)touchesBeganWithEvent:(NSEvent *)event {
    [super touchesBeganWithEvent:event];
    NSTouch *touch = _finger ? nil : [[event touchesMatchingPhase:NSTouchPhaseBegan inView:self.view] anyObject];
    if (touch) {
        _finger = [touch.identity retain];
        _point = [touch locationInView:self.view];
        [self sendMouse:cc::MouseEvent::Type::MOVE at:_point];
        [self sendMouse:cc::MouseEvent::Type::DOWN at:_point];
    }
    self.state = self.state == NSGestureRecognizerStatePossible ? NSGestureRecognizerStateBegan : NSGestureRecognizerStateChanged;
}

- (void)touchesMovedWithEvent:(NSEvent *)event {
    [super touchesMovedWithEvent:event];
    if (NSTouch *touch = [self fingerIn:event phase:NSTouchPhaseMoved]) {
        [self sendMouse:cc::MouseEvent::Type::MOVE at:[touch locationInView:self.view]];
    }
    self.state = NSGestureRecognizerStateChanged;
}

- (void)touchesEndedWithEvent:(NSEvent *)event {
    [super touchesEndedWithEvent:event];
    if (NSTouch *touch = [self fingerIn:event phase:NSTouchPhaseEnded]) {
        NSPoint point = [touch locationInView:self.view];
        if (!NSEqualPoints(point, _point)) [self sendMouse:cc::MouseEvent::Type::MOVE at:point];
        [self lift];
    }
    BOOL touching = [event touchesMatchingPhase:NSTouchPhaseTouching inView:self.view].count > 0;
    self.state = touching ? NSGestureRecognizerStateChanged : NSGestureRecognizerStateEnded;
}

- (void)touchesCancelledWithEvent:(NSEvent *)event {
    [super touchesCancelledWithEvent:event];
    [self lift];
    self.state = NSGestureRecognizerStateCancelled;
}

- (void)reset {
    [self lift];
    [super reset];
}
@end

@implementation View {
    cc::MouseEvent _mouseEvent;
    cc::KeyboardEvent _keyboardEvent;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.delegate = self;
    layer.autoresizingMask = true;
    layer.needsDisplayOnBoundsChange = true;
    return layer;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    if (self = [super initWithFrame:frameRect]) {
        // View is used as a subview, so the resize message needs to be handled manually.
        SDL_AddEventWatch(MetalViewEventWatch, (__bridge void*)(self));
        [self.window makeFirstResponder:self];
        int pixelRatio = [[NSScreen mainScreen] backingScaleFactor];
        CGSize size = CGSizeMake(frameRect.size.width * pixelRatio, frameRect.size.height * pixelRatio);
        // Create CAMetalLayer
        self.wantsLayer = YES;
        // Config metal layer
        CAMetalLayer *layer = (CAMetalLayer *)self.layer;
        layer.drawableSize = size;
        layer.contentsScale = pixelRatio;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.device = self.device = [MTLCreateSystemDefaultDevice() autorelease];
        layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        // Keep the previous drawable at its native size until the resized frame arrives.
        self.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;

        // Add tracking area to receive mouse move events.
        NSRect rect = {0, 0, size.width, size.height};
        NSTrackingArea *trackingArea = [[[NSTrackingArea alloc] initWithRect:rect
                                                                     options:(NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                                                       owner:self
                                                                    userInfo:nil] autorelease];
        [self addTrackingArea:trackingArea];
        [self addGestureRecognizer:[[[ViewTouchRecognizer alloc] init] autorelease]];
    }
    return self;
}

- (void)drawInMTKView:(MTKView *)view {
    //cc::Application::getInstance()->tick();
}

- (void)mtkView:(nonnull MTKView *)view drawableSizeWillChange:(CGSize)size {
    cc::WindowEvent ev;
    ev.windowId = [self getWindowId];
    ev.type = cc::WindowEvent::Type::RESIZED;
    ev.width = static_cast<int>(size.width);
    ev.height = static_cast<int>(size.height);
    cc::events::WindowEvent::broadcast(ev);
}

- (void)displayLayer:(CALayer *)layer {
    //cc::Application::getInstance()->tick();
}

- (void)setFrameSize:(NSSize)newSize {
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;

    CGSize nativeSize = [self convertSizeToBacking:newSize];
    [super setFrameSize:newSize];
    layer.drawableSize = nativeSize;
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    layer.contentsScale = self.window.backingScaleFactor;
    auto size = [[self.window contentView] frame].size;
    auto width = size.width * self.window.backingScaleFactor;
    auto height = size.height * self.window.backingScaleFactor;

    if (width > 0 && height > 0) {
        [super setFrameSize:size];
        layer.drawableSize = CGSizeMake(width, height);
    }
}

- (void)flagsChanged:(NSEvent *)event {
    int keyCode = translateKeycode(event.keyCode);
    updateModifierKeyState(keyCode);
    auto action = getModifierKeyAction(keyCode);

    // NOTE: in some cases, flagsChanged event may return some wrong keyCodes
    // For example:
    // - when you long press the capslock key, you may get the keyCode -1
    // - when you press ctrl + space, you may get the keyCode 65
    if (action == cc::KeyboardEvent::Action::UNKNOWN) {
        return;
    }
    _keyboardEvent.windowId = [self getWindowId];
    _keyboardEvent.key = keyCode;
    _keyboardEvent.action = action;
    [self setModifierFlags:event];
    cc::events::Keyboard::broadcast(_keyboardEvent);
}

- (void)setModifierFlags:(NSEvent *)event {
    NSEventModifierFlags modifierFlags = event.modifierFlags;
    if (modifierFlags & NSEventModifierFlagShift)
        _keyboardEvent.shiftKeyActive = true;
    else
        _keyboardEvent.shiftKeyActive = false;

    if (modifierFlags & NSEventModifierFlagControl)
        _keyboardEvent.ctrlKeyActive = true;
    else
        _keyboardEvent.ctrlKeyActive = false;

    if (modifierFlags & NSEventModifierFlagOption)
        _keyboardEvent.altKeyActive = true;
    else
        _keyboardEvent.altKeyActive = false;

    if (modifierFlags & NSEventModifierFlagCommand)
        _keyboardEvent.metaKeyActive = true;
    else
        _keyboardEvent.metaKeyActive = false;
}

/**
 * The wheel and a trackpad's scroll, in place of SDL's. SDL 2.28 reads deltaY, which a trackpad gives in lines and mostly
 * as nothing (a 0.7 about every fourth event), so a scroll by it stutters. A trackpad's scrollingDelta is its travel in
 * points, every event; TRACKPAD_POINTS_PER_NOTCH of them are a wheel notch. A mouse's wheel keeps SDL's whole notches.
 * The event goes no further, so SDL does not send it as well.
 */
- (void)scrollWheel:(NSEvent *)event {
    // A browser gives the web build a trackpad's travel in points, a notch for each 24 (pal's wheelSensitivityFactor of
    // 5 over the 120 of a notch), which scrolls too fast; a notch for each 60 is two and a half times slower.
    constexpr CGFloat TRACKPAD_POINTS_PER_NOTCH = 60;
    cc::MouseEvent wheel;
    wheel.type = cc::MouseEvent::Type::WHEEL;
    wheel.windowId = [self getWindowId];
    if (event.hasPreciseScrollingDeltas) {
        wheel.x = static_cast<float>(-event.scrollingDeltaX / TRACKPAD_POINTS_PER_NOTCH);
        wheel.y = static_cast<float>(event.scrollingDeltaY / TRACKPAD_POINTS_PER_NOTCH);
    } else {
        wheel.x = static_cast<float>(event.deltaX > 0 ? floor(-event.deltaX) : ceil(-event.deltaX));
        wheel.y = static_cast<float>(event.deltaY > 0 ? ceil(event.deltaY) : floor(event.deltaY));
    }
    if (wheel.x == 0 && wheel.y == 0) return;
    cc::events::Mouse::broadcast(wheel);
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    // AppKit hit-tests this Metal view; the enclosing SDL content view owns the click-through policy.
    return [self.superview acceptsFirstMouse:event];
}

- (int)getWindowId {
    auto *windowMgr = CC_GET_PLATFORM_INTERFACE(cc::SystemWindowManager);
    auto *window = windowMgr->getWindowFromNSWindow([self window]);
    return window->getWindowId();
}
@end
