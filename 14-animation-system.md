# Chapter 14: Animation System

Android's animation system has evolved across four generations of APIs. Each
generation addresses a wider class of motion -- from simple view-level
transforms through physics-based spring models to coordinated window-manager
shell transitions.  This chapter traces the full path an animated value takes
from application code to the compositor.  It examines every major subsystem in
detail.  It also shows how the pieces connect through Choreographer's
VSYNC-driven timing pulse.

---

## 14.1 Animation Architecture Overview

### 14.1.1 Four Generations of Animation

Android provides four distinct animation layers, each built atop the one
before it:

| Generation | API Level | Package / Location | Scope |
|---|---|---|---|
| View Animation (legacy) | 1 | `android.view.animation` | Matrix + alpha on a single View |
| Property Animation | 11 | `android.animation` | Arbitrary typed property on any Object |
| Transition Framework | 19 | `android.transition` | Scene-change choreography across a ViewGroup |
| Shell Transitions | 12L+ | `com.android.wm.shell.transition` | Cross-window, cross-task WM transitions |

Additionally, the platform provides specialized subsystems for physics-based
motion (`DynamicAnimation`, `SpringAnimation`, `FlingAnimation`), native
RenderThread animations (HWUI), and drawable-level animations
(`AnimatedVectorDrawable`).

### 14.1.2 End-to-End Animation Data Flow

```mermaid
graph TD
    subgraph "Application Process"
        A[App Code: animator.start] --> B[AnimationHandler]
        B --> C[Choreographer CALLBACK_ANIMATION]
        C --> D[ValueAnimator.doAnimationFrame]
        D --> E[PropertyValuesHolder.setAnimatedValue]
        E --> F[View.setTranslationX / setAlpha / ...]
        F --> G[RenderNode property update]
    end

    subgraph "RenderThread"
        G --> H[HWUI AnimatorManager.pushStaging]
        H --> I[BaseRenderNodeAnimator.animate]
        I --> J[RenderNode draw ops]
        J --> K[SurfaceFlinger composition]
    end

    subgraph "System Server WM"
        L[Transition request] --> M[TransitionController]
        M --> N[SurfaceAnimator creates leash]
        N --> O[SurfaceAnimationRunner]
        O --> P[ValueAnimator on SurfaceAnimationThread]
        P --> Q[SurfaceControl.Transaction]
        Q --> K
    end

    subgraph "Shell Process"
        R[Transitions.java onTransitionReady] --> S[TransitionHandler.startAnimation]
        S --> T[DefaultTransitionHandler]
        T --> U[Animation on SurfaceControl]
        U --> K
    end
```

### 14.1.3 Timing Infrastructure

All animations on the UI thread share a single timing source: the
**Choreographer**.  Choreographer receives VSYNC signals from the display
subsystem and dispatches five ordered callback types every frame:

```
// frameworks/base/core/java/android/view/Choreographer.java, lines 336-377

CALLBACK_INPUT       = 0   // Input events
CALLBACK_ANIMATION   = 1   // Animator frame callbacks
CALLBACK_INSETS_ANIMATION = 2   // WindowInsetsAnimation updates
CALLBACK_TRAVERSAL   = 3   // View measure/layout/draw
CALLBACK_COMMIT      = 4   // Post-draw commit; reports a corrected frame start time
```

The `CALLBACK_COMMIT` phase runs after traversal.  The documentation says it
reports a better estimate of the frame's true start time.  Callers use this
estimate to correct for delays caused by heavy layout work.  Note that in
Android 17 the `AnimationHandler` no longer posts per-animator commit
callbacks.  The start-time commit/jank-compensation hook that earlier releases
bolted onto each `ValueAnimator` has been removed (see §14.3.12).

The `AnimationHandler` registers a `VsyncCallback` with Choreographer that,
on each VSYNC, iterates all registered `AnimationFrameCallback` instances --
which includes every running `ValueAnimator` and `DynamicAnimation`.

```mermaid
sequenceDiagram
    participant VSYNC as Display VSYNC
    participant Choreo as Choreographer
    participant AH as AnimationHandler
    participant VA as ValueAnimator
    participant Obj as Target Object
    participant RT as RenderThread

    VSYNC->>Choreo: VSYNC signal
    Choreo->>AH: onVsync(FrameData)
    AH->>AH: doAnimationFrame(frameTime)
    AH->>VA: doAnimationFrame(frameTime)
    VA->>VA: animateValue(fraction)
    VA->>Obj: setValue(interpolated)
    Obj->>RT: invalidate / property push
    RT->>RT: draw frame
```

### 14.1.4 Key Source Directories

| Directory | Contents |
|---|---|
| `frameworks/base/core/java/android/view/animation/` | View Animation classes |
| `frameworks/base/core/java/android/animation/` | Property Animation framework |
| `frameworks/base/core/java/android/transition/` | Transition Framework |
| `frameworks/base/libs/hwui/` (Animator*) | Native HWUI animators |
| `frameworks/base/core/java/android/view/Choreographer.java` | Timing pulse |
| `frameworks/base/services/core/java/com/android/server/wm/` (anim) | WM animation infrastructure |
| `frameworks/base/libs/WindowManager/Shell/src/.../transition/` | Shell transitions |
| `frameworks/base/libs/WindowManager/Shell/src/.../back/` | Predictive back |
| `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/` | Physics animations |
| `frameworks/libs/systemui/tunable/` | Runtime motion and spring tuning |

### 14.1.5 Thread Model

Understanding which thread runs each animation type is critical for
performance analysis:

```mermaid
graph TD
    subgraph "UI Thread (Main Looper)"
        VA[ValueAnimator]
        OA[ObjectAnimator]
        AS[AnimatorSet]
        VPA[ViewPropertyAnimator]
        SA[SpringAnimation]
        FA[FlingAnimation]
        LT[LayoutTransition]
        TF[Transition Framework]
    end

    subgraph "RenderThread"
        HWUI[HWUI BaseRenderNodeAnimator]
        AVD[AnimatedVectorDrawable native]
    end

    subgraph "AnimationThread (system_server)"
        AT[Animation pre-processing and finish callbacks]
    end

    subgraph "SurfaceAnimationThread (system_server)"
        SAR[SurfaceAnimationRunner animator loop]
    end

    subgraph "Shell Main Thread"
        ST[Shell Transitions]
        DTH[DefaultTransitionHandler]
        BAC[BackAnimationController]
    end
```

The key insight is that only **AnimatedVectorDrawable** (API 25+) and other
HWUI `RenderNodeAnimator`-backed animations run natively on the RenderThread.
This makes them immune to UI thread jank.  **ViewPropertyAnimator**, despite
its name, is a convenience wrapper that drives a plain `ValueAnimator` on the
UI thread (`frameworks/base/core/java/android/view/ViewPropertyAnimator.java`,
line 860).  It and all other Java-based animations run on the UI thread.  Garbage
collection, heavy layout, or other main-thread work can interrupt them.

### 14.1.6 Animation Coordination Across Processes

Modern Android animations often span multiple processes:

```mermaid
sequenceDiagram
    participant App as App Process
    participant SS as System Server (WM)
    participant Shell as Shell Process
    participant SF as SurfaceFlinger

    Note over App: User taps launcher icon
    App->>SS: startActivity()
    SS->>SS: Create Transition, collect windows
    SS->>SS: Wait for window draws
    SS->>Shell: onTransitionReady(TransitionInfo)
    Shell->>Shell: DefaultTransitionHandler.startAnimation()
    loop each frame
        Shell->>SF: SurfaceControl.Transaction
        SF->>SF: Compose and present
    end
    Shell->>SS: finishTransition()
    SS->>App: Activity fully visible
```

The animation runs in the Shell process, but it affects surfaces from the
App process.  This decoupling means app jank does not affect system
transition animations.

### 14.1.7 Animation Duration and Scale

All animations in Android are subject to the global animation scale settings.
There are three independent scale factors:

| Setting | Affects | Default |
|---|---|---|
| `animator_duration_scale` | Property animations (ValueAnimator, etc.) | 1.0 |
| `window_animation_scale` | Window open/close animations | 1.0 |
| `transition_animation_scale` | Activity transitions | 1.0 |

These can be modified through Developer Options or programmatically:

```bash
adb shell settings put global animator_duration_scale 2.0
adb shell settings put global window_animation_scale 0.5
adb shell settings put global transition_animation_scale 0
```

When any scale is set to 0, the corresponding animations are disabled
(complete instantly).

### 14.1.8 Frame Budget

At 60Hz, each frame has a budget of 16.67ms.  At 120Hz, the budget is
8.33ms.  The animation callback must complete within a fraction of this
budget to allow time for layout, draw, and GPU work:

| Phase | Budget (60Hz) | Budget (120Hz) |
|---|---|---|
| INPUT callbacks | ~1ms | ~0.5ms |
| ANIMATION callbacks | ~2ms | ~1ms |
| INSETS_ANIMATION | ~0.5ms | ~0.3ms |
| TRAVERSAL (layout + draw) | ~10ms | ~5ms |
| GPU render | ~3ms | ~1.5ms |
| **Total** | **~16.5ms** | **~8.3ms** |

Exceeding the budget causes frame drops (jank).  Choreographer logs a
warning when more than 30 frames are skipped.

---

## 14.2 View Animation (Legacy)

### 14.2.1 Overview

The original animation framework, present since API 1, operates by applying a
`Transformation` (matrix + alpha) to a View during the drawing phase.
Crucially, View Animations **do not change the actual layout properties** of
the view -- a translated view still receives touch events at its original
position.

Source directory:
`frameworks/base/core/java/android/view/animation/` (30 files)

### 14.2.2 The Animation Base Class

The abstract class `Animation` defines the lifecycle:

```
// frameworks/base/core/java/android/view/animation/Animation.java, lines 47-84

public abstract class Animation implements Cloneable {
    public static final int INFINITE = -1;
    public static final int RESTART = 1;
    public static final int REVERSE = 2;
    public static final int START_ON_FIRST_FRAME = -1;

    public static final int ABSOLUTE = 0;
    public static final int RELATIVE_TO_SELF = 1;
    public static final int RELATIVE_TO_PARENT = 2;

    public static final int ZORDER_NORMAL = 0;
    public static final int ZORDER_TOP = 1;
    public static final int ZORDER_BOTTOM = -1;
    ...
}
```

Key internal state (lines 113-237):

| Field | Type | Purpose |
|---|---|---|
| `mEnded` | boolean | Set by `getTransformation()` when animation ends |
| `mStarted` | boolean | Set on first frame |
| `mCycleFlip` | boolean | Toggles in REVERSE repeat mode |
| `mInitialized` | boolean | Must be true before playing |
| `mFillBefore` | boolean | Apply transform before start (default true) |
| `mFillAfter` | boolean | Persist transform after end |
| `mStartTime` | long | Absolute start time in millis |
| `mDuration` | long | Duration of one cycle |
| `mRepeatCount` | int | Number of repeats (0 = play once) |
| `mRepeatMode` | int | RESTART or REVERSE |
| `mInterpolator` | Interpolator | Easing curve |
| `mScaleFactor` | float | Scale for pivot points |

The lifecycle is driven by `getTransformation(long, Transformation)`, which
computes elapsed time, applies the interpolator, and calls the abstract method
`applyTransformation(float interpolatedTime, Transformation t)`.

```mermaid
stateDiagram-v2
    [*] --> NotStarted
    NotStarted --> Initialized: initialize w h pw ph
    Initialized --> Running: getTransformation first call
    Running --> Running: getTransformation each frame
    Running --> Repeating: repeat count not exhausted
    Repeating --> Running: next cycle
    Running --> Ended: duration exhausted
    Ended --> [*]
    Running --> Cancelled: cancel
    Cancelled --> [*]
```

### 14.2.3 Transformation

The `Transformation` class (lines 39-55) encapsulates what a View Animation
produces:

```
// frameworks/base/core/java/android/view/animation/Transformation.java, lines 39-55

public class Transformation {
    public static final int TYPE_IDENTITY = 0x0;
    public static final int TYPE_ALPHA = 0x1;
    public static final int TYPE_MATRIX = 0x2;
    public static final int TYPE_BOTH = TYPE_ALPHA | TYPE_MATRIX;

    protected Matrix mMatrix;
    protected float mAlpha;
    protected int mTransformationType;
    ...
}
```

A `Transformation` holds a `Matrix` (for translate/rotate/scale) and an
`alpha` value.  The `compose(Transformation)` method concatenates two
transformations, which is how `AnimationSet` combines child animations.

### 14.2.4 Concrete Animation Subclasses

#### AlphaAnimation

The simplest animation -- modifies only the alpha component:

```
// frameworks/base/core/java/android/view/animation/AlphaAnimation.java, lines 69-72

@Override
protected void applyTransformation(float interpolatedTime, Transformation t) {
    final float alpha = mFromAlpha;
    t.setAlpha(alpha + ((mToAlpha - alpha) * interpolatedTime));
}
```

Note `willChangeTransformationMatrix()` returns false (line 75) -- no matrix
modification, just alpha blending.

#### TranslateAnimation

Moves a view by modifying the matrix translation:

```
// frameworks/base/core/java/android/view/animation/TranslateAnimation.java, lines 173-184

@Override
protected void applyTransformation(float interpolatedTime, Transformation t) {
    float dx = mFromXDelta;
    float dy = mFromYDelta;
    if (mFromXDelta != mToXDelta) {
        dx = mFromXDelta + ((mToXDelta - mFromXDelta) * interpolatedTime);
    }
    if (mFromYDelta != mToYDelta) {
        dy = mFromYDelta + ((mToYDelta - mFromYDelta) * interpolatedTime);
    }
    t.getMatrix().setTranslate(dx, dy);
}
```

The `initialize()` method (line 187) resolves value types:

- `ABSOLUTE` -- pixel values used directly
- `RELATIVE_TO_SELF` -- multiplied by the view's own dimensions
- `RELATIVE_TO_PARENT` -- multiplied by the parent's dimensions

#### RotateAnimation

Rotates around a configurable pivot point:

```
// frameworks/base/core/java/android/view/animation/RotateAnimation.java, lines 167-176

@Override
protected void applyTransformation(float interpolatedTime, Transformation t) {
    float degrees = mFromDegrees + ((mToDegrees - mFromDegrees) * interpolatedTime);
    float scale = getScaleFactor();
    if (mPivotX == 0.0f && mPivotY == 0.0f) {
        t.getMatrix().setRotate(degrees);
    } else {
        t.getMatrix().setRotate(degrees, mPivotX * scale, mPivotY * scale);
    }
}
```

#### ScaleAnimation

Scales with pivot support; resolves from/to values which may be fractions
or dimensions:

```
// frameworks/base/core/java/android/view/animation/ScaleAnimation.java, lines 242-260

@Override
protected void applyTransformation(float interpolatedTime, Transformation t) {
    float sx = 1.0f;
    float sy = 1.0f;
    float scale = getScaleFactor();
    if (mFromX != 1.0f || mToX != 1.0f) {
        sx = mFromX + ((mToX - mFromX) * interpolatedTime);
    }
    if (mFromY != 1.0f || mToY != 1.0f) {
        sy = mFromY + ((mToY - mFromY) * interpolatedTime);
    }
    if (mPivotX == 0 && mPivotY == 0) {
        t.getMatrix().setScale(sx, sy);
    } else {
        t.getMatrix().setScale(sx, sy, scale * mPivotX, scale * mPivotY);
    }
}
```

### 14.2.5 AnimationSet

`AnimationSet` groups multiple animations that play together.
Its `getTransformation()` iterates children in reverse order and calls
`compose()` to concatenate their transformations:

```
// frameworks/base/core/java/android/view/animation/AnimationSet.java, lines 390-423

@Override
public boolean getTransformation(long currentTime, Transformation t) {
    final int count = mAnimations.size();
    final ArrayList<Animation> animations = mAnimations;
    final Transformation temp = mTempTransformation;

    boolean more = false;
    boolean started = false;
    boolean ended = true;

    t.clear();

    for (int i = count - 1; i >= 0; --i) {
        final Animation a = animations.get(i);
        temp.clear();
        more = a.getTransformation(currentTime, temp, getScaleFactor()) || more;
        t.compose(temp);
        started = started || a.hasStarted();
        ended = a.hasEnded() && ended;
    }
    ...
}
```

Properties like `duration`, `fillBefore`, `fillAfter`, and `repeatMode` can
be pushed down to child animations via property flags (lines 57-64):

```
// AnimationSet.java, lines 57-64
private static final int PROPERTY_FILL_AFTER_MASK         = 0x1;
private static final int PROPERTY_FILL_BEFORE_MASK        = 0x2;
private static final int PROPERTY_REPEAT_MODE_MASK        = 0x4;
private static final int PROPERTY_START_OFFSET_MASK       = 0x8;
private static final int PROPERTY_SHARE_INTERPOLATOR_MASK = 0x10;
private static final int PROPERTY_DURATION_MASK           = 0x20;
private static final int PROPERTY_MORPH_MATRIX_MASK       = 0x40;
private static final int PROPERTY_CHANGE_BOUNDS_MASK      = 0x80;
```

### 14.2.6 Interpolators

The `android.view.animation` package provides 12 built-in interpolators:

| Interpolator | Formula / Behavior | Typical Use |
|---|---|---|
| `AccelerateDecelerateInterpolator` | `cos((t+1)*PI)/2 + 0.5` | Default; natural motion |
| `AccelerateInterpolator` | `t^(2*factor)` | Exit animations |
| `DecelerateInterpolator` | `1 - (1-t)^(2*factor)` | Enter animations |
| `LinearInterpolator` | `t` | Constant velocity |
| `BounceInterpolator` | Piecewise quadratic | Bounce at end |
| `OvershootInterpolator` | Cubic overshoot | Spring-like |
| `AnticipateInterpolator` | Pull back then shoot | Cartoon wind-up |
| `AnticipateOvershootInterpolator` | Both anticipation and overshoot | Combined |
| `CycleInterpolator` | `sin(2*PI*cycles*t)` | Shake/wiggle |
| `PathInterpolator` | Custom Bezier / SVG path | Material motion |
| `BackGestureInterpolator` | Back gesture curves | Predictive back |
| `BaseInterpolator` | Abstract base | Custom implementations |

The `AccelerateDecelerateInterpolator` formula is elegantly concise:

```
// frameworks/base/core/java/android/view/animation/AccelerateDecelerateInterpolator.java, line 43

public float getInterpolation(float input) {
    return (float)(Math.cos((input + 1) * Math.PI) / 2.0f) + 0.5f;
}
```

### 14.2.7 PathInterpolator

Introduced in API 21 for Material Design motion, `PathInterpolator` maps
any `Path` from (0,0) to (1,1) into an interpolation curve.  The path is
approximated into discrete (x,y) pairs, then binary search finds the y
value for any input t:

```
// frameworks/base/core/java/android/view/animation/PathInterpolator.java, lines 209-240

@Override
public float getInterpolation(float t) {
    if (t <= 0) return 0;
    else if (t >= 1) return 1;

    // Binary search for the correct x to interpolate between.
    int startIndex = 0;
    int endIndex = mX.length - 1;
    while (endIndex - startIndex > 1) {
        int midIndex = (startIndex + endIndex) / 2;
        if (t < mX[midIndex]) {
            endIndex = midIndex;
        } else {
            startIndex = midIndex;
        }
    }
    float xRange = mX[endIndex] - mX[startIndex];
    if (xRange == 0) return mY[startIndex];
    float tInRange = t - mX[startIndex];
    float fraction = tInRange / xRange;
    float startY = mY[startIndex];
    float endY = mY[endIndex];
    return startY + (fraction * (endY - startY));
}
```

Three construction modes are supported:

- **Quadratic Bezier**: `PathInterpolator(controlX, controlY)` -- one control point
- **Cubic Bezier**: `PathInterpolator(cx1, cy1, cx2, cy2)` -- two control points
- **SVG Path Data**: via `pathData` XML attribute, parsed through `PathParser`

All interpolators implement `NativeInterpolator` to provide a native handle
for HWUI RenderThread animations.

### 14.2.8 View Animation Class Hierarchy

```mermaid
classDiagram
    class Animation {
        <<abstract>>
        +applyTransformation(float, Transformation)*
        +initialize(int, int, int, int)
        +getTransformation(long, Transformation) boolean
        +start()
        +cancel()
        +setDuration(long)
        +setInterpolator(Interpolator)
        +setRepeatCount(int)
        +setRepeatMode(int)
        +setFillAfter(boolean)
        +setAnimationListener(AnimationListener)
    }
    class AlphaAnimation {
        -float mFromAlpha
        -float mToAlpha
    }
    class TranslateAnimation {
        -float mFromXDelta
        -float mToXDelta
        -float mFromYDelta
        -float mToYDelta
    }
    class RotateAnimation {
        -float mFromDegrees
        -float mToDegrees
        -float mPivotX
        -float mPivotY
    }
    class ScaleAnimation {
        -float mFromX, mToX
        -float mFromY, mToY
        -float mPivotX, mPivotY
    }
    class AnimationSet {
        -ArrayList~Animation~ mAnimations
        +addAnimation(Animation)
    }
    class ClipRectAnimation
    class ExtendAnimation
    class TranslateXAnimation
    class TranslateYAnimation

    Animation <|-- AlphaAnimation
    Animation <|-- TranslateAnimation
    Animation <|-- RotateAnimation
    Animation <|-- ScaleAnimation
    Animation <|-- AnimationSet
    Animation <|-- ClipRectAnimation
    Animation <|-- ExtendAnimation
    TranslateAnimation <|-- TranslateXAnimation
    TranslateAnimation <|-- TranslateYAnimation
```

### 14.2.9 Limitations of View Animation

1. **No property change**: The animation applies a visual-only transformation.
   The view's `left`, `top`, `width`, `height` are unchanged, so hit testing
   uses the original bounds.

2. **View-only**: Cannot animate arbitrary objects or non-View properties.

3. **Limited types**: Only matrix (translate/rotate/scale) and alpha.  No
   color animations, no arbitrary typed values.

4. **Composition by matrix multiplication**: AnimationSet concatenates
   matrices, which limits complex multi-property coordination.

These limitations motivated the Property Animation framework in API 11.

### 14.2.10 The getTransformation() Core Loop

The heart of View Animation is the `getTransformation()` method that
computes the transformation for each frame.  This is the complete algorithm
(lines 1010-1079):

```
// frameworks/base/core/java/android/view/animation/Animation.java, lines 1010-1079

public boolean getTransformation(long currentTime, Transformation outTransformation) {
    if (mStartTime == -1) {
        mStartTime = currentTime;
    }

    final long startOffset = getStartOffset();
    final long duration = mDuration;
    float normalizedTime;
    if (duration != 0) {
        normalizedTime = ((float) (currentTime - (mStartTime + startOffset))) /
                (float) duration;
    } else {
        // time is a step-change with a zero duration
        normalizedTime = currentTime < mStartTime ? 0.0f : 1.0f;
    }

    final boolean expired = normalizedTime >= 1.0f || isCanceled();
    mMore = !expired;

    if (!mFillEnabled) normalizedTime = Math.max(Math.min(normalizedTime, 1.0f), 0.0f);

    if ((normalizedTime >= 0.0f || mFillBefore) && (normalizedTime <= 1.0f || mFillAfter)) {
        if (!mStarted) {
            fireAnimationStart();
            mStarted = true;
            ...
        }
        if (mFillEnabled) normalizedTime = Math.max(Math.min(normalizedTime, 1.0f), 0.0f);
        if (mCycleFlip) {
            normalizedTime = 1.0f - normalizedTime;
        }
        getTransformationAt(normalizedTime, outTransformation);
    }

    if (expired) {
        if (mRepeatCount == mRepeated || isCanceled()) {
            if (!mEnded) {
                mEnded = true;
                guard.close();
                fireAnimationEnd();
            }
        } else {
            if (mRepeatCount > 0) {
                mRepeated++;
            }
            if (mRepeatMode == REVERSE) {
                mCycleFlip = !mCycleFlip;
            }
            mStartTime = -1;
            mMore = true;
            fireAnimationRepeat();
        }
    }
    ...
    return mMore;
}
```

The algorithm breaks down into these steps:

1. **Start time initialization**: On the first call, `mStartTime` is set to
   `currentTime`, implementing the `START_ON_FIRST_FRAME` behavior.

2. **Normalized time computation**: `normalizedTime = (currentTime - startTime - offset) / duration`.
   This yields a value in [0, 1] representing progress through one cycle.

3. **Expiration check**: If `normalizedTime >= 1.0`, the current cycle is
   complete.

4. **Fill clamping**: If `mFillEnabled` is true, the normalized time is
   clamped to [0, 1] to prevent extrapolation.

5. **Cycle flip**: In REVERSE repeat mode, `mCycleFlip` alternates between
   true/false each repeat, and when true, the time is inverted: `1.0 - normalizedTime`.

6. **Transformation application**: `getTransformationAt()` applies the
   interpolator and calls the subclass `applyTransformation()`.

7. **Repeat handling**: If the animation has expired but the repeat count
   is not exhausted, `mStartTime` is reset to -1.  Also `mMore` is set to
   true, to continue on the next frame.

### 14.2.11 resolveSize: Value Type Resolution

The `resolveSize()` method (line 1184) converts animation values to pixels
based on their type:

```
// Animation.java, lines 1184-1195

protected float resolveSize(int type, float value, int size, int parentSize) {
    switch (type) {
        case ABSOLUTE:
            return value;
        case RELATIVE_TO_SELF:
            return size * value;
        case RELATIVE_TO_PARENT:
            return parentSize * value;
        default:
            return value;
    }
}
```

This enables XML declarations like `android:fromXDelta="50%"` (relative to
self) or `android:fromXDelta="50%p"` (relative to parent).

### 14.2.12 View Animation in Window Manager Context

View Animations are also used internally by the Window Manager for legacy
window transitions.  `WindowAnimationSpec` wraps a view `Animation` to
apply it to a `SurfaceControl` instead of a View.  The animation's
`Transformation` matrix is converted into `SurfaceControl.Transaction`
operations (setMatrix, setAlpha, setWindowCrop).  The animation's position
offset is baked into the matrix via `postTranslate()`.  It is not applied
with a separate `setPosition` call.

### 14.2.13 Interpolator Native Bridge

All built-in interpolators implement `NativeInterpolator`, which provides
a `createNativeInterpolator()` method returning a native handle.  This
handle is used by HWUI to run the same interpolation curve on the
RenderThread without crossing the JNI boundary per frame:

```
// AccelerateDecelerateInterpolator.java, lines 47-50

/** @hide */
@Override
public long createNativeInterpolator() {
    return NativeInterpolatorFactory.createAccelerateDecelerateInterpolator();
}
```

The native implementation in `frameworks/base/libs/hwui/Interpolator.cpp`
mirrors the Java formulas exactly, ensuring visual consistency between
UI-thread and RenderThread animations.

### 14.2.14 View Animation File Summary

| File | Purpose |
|---|---|
| `Animation.java` | Abstract base class |
| `AnimationSet.java` | Group of simultaneous animations |
| `AnimationUtils.java` | Loading helpers, currentAnimationTimeMillis |
| `Transformation.java` | Matrix + alpha container |
| `AlphaAnimation.java` | Opacity animation |
| `TranslateAnimation.java` | Position animation |
| `RotateAnimation.java` | Rotation animation |
| `ScaleAnimation.java` | Scale animation |
| `ClipRectAnimation.java` | Clip rect animation |
| `ExtendAnimation.java` | Edge extension animation |
| `TranslateXAnimation.java` | X-only translation (optimized) |
| `TranslateYAnimation.java` | Y-only translation (optimized) |
| `PathInterpolator.java` | Bezier/path-based interpolation |
| `AccelerateDecelerateInterpolator.java` | Default cosine ease |
| `AccelerateInterpolator.java` | Power-curve acceleration |
| `DecelerateInterpolator.java` | Power-curve deceleration |
| `LinearInterpolator.java` | Identity function |
| `BounceInterpolator.java` | Bounce at end |
| `OvershootInterpolator.java` | Cubic overshoot |
| `AnticipateInterpolator.java` | Wind-up before motion |
| `AnticipateOvershootInterpolator.java` | Combined wind-up and overshoot |
| `CycleInterpolator.java` | Sine cycle |
| `BackGestureInterpolator.java` | Back gesture curves |
| `BaseInterpolator.java` | Abstract base for interpolators |
| `Interpolator.java` | Interface extending TimeInterpolator |
| `LayoutAnimationController.java` | Staggered child animations |
| `GridLayoutAnimationController.java` | Grid-based staggered animations |

---

## 14.3 Property Animation

### 14.3.1 Overview

Introduced in Android 3.0 (API 11), the Property Animation framework is the
modern workhorse of Android animation.  It animates **actual properties** on
**any Java object** -- not just views.  When you animate `View.setTranslationX`,
the property genuinely changes, so hit testing, layout, and accessibility
all reflect the animated state.

Source directory:
`frameworks/base/core/java/android/animation/` (33 files)

### 14.3.2 Core Class Hierarchy

```mermaid
classDiagram
    class Animator {
        <<abstract>>
        +start()
        +cancel()
        +end()
        +pause()
        +resume()
        +setDuration(long) Animator
        +setInterpolator(TimeInterpolator)
        +addListener(AnimatorListener)
        +isRunning() boolean
    }
    class ValueAnimator {
        -long mDuration = 300
        -long mStartDelay
        -int mRepeatCount
        -int mRepeatMode
        -TimeInterpolator mInterpolator
        -PropertyValuesHolder[] mValues
        +ofInt(int...) ValueAnimator$
        +ofFloat(float...) ValueAnimator$
        +ofArgb(int...) ValueAnimator$
        +ofObject(TypeEvaluator, Object...) ValueAnimator$
        +ofPropertyValuesHolder(PropertyValuesHolder...) ValueAnimator$
        +setEvaluator(TypeEvaluator)
        +getAnimatedValue() Object
        +addUpdateListener(AnimatorUpdateListener)
    }
    class ObjectAnimator {
        -Object mTarget
        -String mPropertyName
        -Property mProperty
        +ofFloat(Object, String, float...) ObjectAnimator$
        +ofInt(Object, String, int...) ObjectAnimator$
        +ofArgb(Object, String, int...) ObjectAnimator$
    }
    class AnimatorSet {
        -ArrayList~Node~ mNodes
        -ArrayMap~Animator,Node~ mNodeMap
        +playTogether(Animator...)
        +playSequentially(Animator...)
        +play(Animator) Builder
    }
    class TimeAnimator {
        +setTimeListener(TimeListener)
    }

    Animator <|-- ValueAnimator
    ValueAnimator <|-- ObjectAnimator
    Animator <|-- AnimatorSet
    ValueAnimator <|-- TimeAnimator
```

### 14.3.3 ValueAnimator Deep Dive

`ValueAnimator.java` is the engine of property animation.

**Key fields** (lines 99-280):

```
// frameworks/base/core/java/android/animation/ValueAnimator.java

private static float sDurationScale = 1.0f;    // System-wide scale (line 99)
long mStartTime = -1;                          // First frame time (line 123)
float mSeekFraction = -1;                      // Seek position (line 129)
private long mDuration = 300;                  // Default 300ms (line 212)
private int mRepeatCount = 0;                  // Default: play once (line 221)
private int mRepeatMode = RESTART;             // RESTART or REVERSE (line 228)
private TimeInterpolator mInterpolator = sDefaultInterpolator;  // (line 247)
PropertyValuesHolder[] mValues;                // Animated properties (line 257)
HashMap<String, PropertyValuesHolder> mValuesMap;  // Name-to-PVH lookup
private String mTraceName;                     // Custom Perfetto trace label (line 280)
```

Note that the `mStartTimeCommitted` "jank compensation" flag present in older
releases is gone in Android 17.  The per-animator commit callback that
adjusted the start time was removed (see §14.3.12).

**Duration Scale**: The system-wide `sDurationScale` multiplies all animation
durations.  Developer Options > "Animator duration scale" modifies this.
`setDurationScale()` (`ValueAnimator.java:310-313`) returns early when the
new scale matches `sDurationScale`.  This avoids dirtying copy-on-write heap
pages across forked processes.
When set to 0, `areAnimatorsEnabled()` returns false (line 411):

```
// ValueAnimator.java, lines 411-413
public static boolean areAnimatorsEnabled() {
    return !(sDurationScale == 0);
}
```

**Factory methods** (lines 445-530):

| Factory | Evaluator | Description |
|---|---|---|
| `ofInt(int...)` | IntEvaluator | Integer range |
| `ofFloat(float...)` | FloatEvaluator | Float range |
| `ofArgb(int...)` | ArgbEvaluator | Color interpolation in linear space (sRGB-to-linear round trip) |
| `ofObject(TypeEvaluator, Object...)` | Custom | Arbitrary type |
| `ofPropertyValuesHolder(PVH...)` | Per-holder | Multi-property |

### 14.3.4 The Animation Frame Loop

When `start()` is called, `ValueAnimator` registers itself with
`AnimationHandler` as an `AnimationFrameCallback`.  The handler schedules
a Choreographer frame callback.  On each VSYNC:

```mermaid
sequenceDiagram
    participant C as Choreographer
    participant AH as AnimationHandler
    participant VA as ValueAnimator
    participant PVH as PropertyValuesHolder
    participant KFS as KeyframeSet
    participant TE as TypeEvaluator
    participant Target as Target Object

    C->>AH: mFrameCallback.onVsync(FrameData)
    AH->>AH: doAnimationFrame(frameTime)
    loop for each AnimationFrameCallback
        AH->>VA: doAnimationFrame(frameTime)
        VA->>VA: animateBasedOnTime(currentTime)
        Note over VA: compute fraction from elapsed time
        VA->>VA: animateValue(fraction)
        Note over VA: apply interpolator to get interpolated fraction
        loop for each PropertyValuesHolder
            VA->>PVH: calculateValue(interpolatedFraction)
            PVH->>KFS: getValue(fraction)
            KFS->>TE: evaluate(fraction, startValue, endValue)
            TE-->>PVH: interpolated value
        end
        VA->>VA: notify AnimatorUpdateListeners
    end
```

The core timing logic in `animateBasedOnTime()` (simplified):

1. Compute `currentIterationFraction = (currentTime - startTime) / duration`
2. Handle repeat: `mOverallFraction` is the raw elapsed/duration ratio
   clamped to `[0, mRepeatCount + 1]`.  Then `getCurrentIterationFraction()`
   subtracts the integer iteration index to get the fraction within the
   current cycle
3. For REVERSE mode, flip fraction on odd iterations
4. Call `animateValue(fraction)` which applies the interpolator

### 14.3.5 ObjectAnimator

`ObjectAnimator` extends `ValueAnimator` to set the animated
value directly on a target object.  It resolves the target property through
two mechanisms:

1. **Property name (String)**: Uses reflection to find `setFoo()` / `getFoo()`
   methods.  For best performance, optimized JNI paths exist for `float` and
   `int` return types.

2. **Property object**: Uses the `Property<T, V>` abstraction which avoids
   reflection entirely.

```
// frameworks/base/core/java/android/animation/ObjectAnimator.java, lines 73-87

@RavenwoodKeepWholeClass
public final class ObjectAnimator extends ValueAnimator {
    private Object mTarget;
    private String mPropertyName;
    private Property mProperty;
    private boolean mAutoCancel = false;
    private String mCachedTraceName;
    ...
}
```

In Android 17 QPR2, `ObjectAnimator.getNameForTrace()` (`ObjectAnimator.java:198-222`)
includes the target class name and, for a `View`, its resource entry name.
For example, it formats `"animator:TextView(id/title):alpha"` when tracing is
active.

Common factory methods:

- `ObjectAnimator.ofFloat(view, "translationX", 0f, 100f)`
- `ObjectAnimator.ofFloat(view, View.TRANSLATION_X, 0f, 100f)` -- preferred; no reflection
- `ObjectAnimator.ofArgb(view, "backgroundColor", Color.RED, Color.BLUE)`

### 14.3.6 PropertyValuesHolder

`PropertyValuesHolder` encapsulates one animated property:
its name/Property reference, the setter/getter methods, the keyframe set,
and the type evaluator.

```
// frameworks/base/core/java/android/animation/PropertyValuesHolder.java, lines 41-80

public class PropertyValuesHolder implements Cloneable {
    String mPropertyName;
    protected Property mProperty;
    Method mSetter = null;
    private Method mGetter = null;
    Class mValueType;
    Keyframes mKeyframes = null;
    ...
}
```

The class maintains static caches of setter/getter methods per class to avoid
repeated reflection:

```
// PropertyValuesHolder.java, lines 93-98
private static Class[] FLOAT_VARIANTS = {float.class, Float.class, double.class,
    int.class, Double.class, Integer.class};
private static Class[] INTEGER_VARIANTS = {int.class, Integer.class, float.class,
    double.class, Float.class, Double.class};
```

### 14.3.7 Keyframes and TypeEvaluators

The `Keyframe` class defines a value at a specific fraction (0.0 to 1.0).
`KeyframeSet` holds the ordered set and performs interpolation between
adjacent keyframes.

Built-in evaluators:

| Evaluator | Operation |
|---|---|
| `IntEvaluator` | `(int)(startValue + fraction * (endValue - startValue))` -- the truncation applies to the whole sum, so a decreasing animation rounds toward the start value |
| `FloatEvaluator` | `startValue + fraction * (endValue - startValue)` |
| `ArgbEvaluator` | Converts R/G/B from sRGB to linear (gamma 2.2), lerps each channel in linear space, converts back to sRGB; alpha is lerped directly |
| `PointFEvaluator` | Interpolates PointF x,y independently |
| `RectEvaluator` | Interpolates Rect left/top/right/bottom |
| `IntArrayEvaluator` | Element-wise int array interpolation |
| `FloatArrayEvaluator` | Element-wise float array interpolation |

### 14.3.8 AnimatorSet and the Dependency Graph

`AnimatorSet` organizes multiple `Animator` instances into
a dependency graph using a node-based internal structure:

```mermaid
graph LR
    subgraph AnimatorSet
        A[Node: fadeIn] -->|before| B[Node: moveRight]
        A -->|before| C[Node: scaleUp]
        B -->|before| D[Node: colorChange]
        C -->|before| D
    end
```

The Builder API chains dependencies:

```java
AnimatorSet set = new AnimatorSet();
set.play(fadeIn).before(moveRight);
set.play(fadeIn).before(scaleUp);
set.play(moveRight).before(colorChange);
set.play(scaleUp).before(colorChange);
```

Internally, AnimatorSet uses an `AnimationEvent` list (line 93) sorted by
time.  On each frame, it processes events whose time has arrived, starting
or ending child animators as needed.

### 14.3.9 AnimationHandler and Background Pausing

`AnimationHandler` manages the per-thread animation loop.

Key mechanism -- **background pausing** (lines 278-294):  When all windows in
a process go to the background, `AnimationHandler` pauses all infinite-duration
animators to save CPU.  It tracks visibility through `mAnimatorRequestors`:

```
// frameworks/base/core/java/android/animation/AnimationHandler.java, lines 278-294

private Choreographer.FrameCallback mPauser = frameTimeNanos -> {
    if (mAnimatorRequestors.size() > 0) {
        return;  // something re-enabled since scheduling
    }
    for (int i = 0; i < mAnimationCallbacks.size(); ++i) {
        AnimationFrameCallback callback = mAnimationCallbacks.get(i);
        if (callback instanceof Animator) {
            Animator animator = ((Animator) callback);
            if (animator.getTotalDuration() == Animator.DURATION_INFINITE
                    && !animator.isPaused()) {
                mPausedAnimators.add(animator);
                animator.pause();
            }
        }
    }
};
```

### 14.3.10 ValueAnimator.start() Complete Flow

The `start()` method (lines 1128-1174) orchestrates the full animation
startup sequence.

#### ValueAnimator.start() Control Flow

```mermaid
flowchart TD
    A[start called] --> B{Looper exists?}
    B -->|No| ERR[throw AndroidRuntimeException]
    B -->|Yes| C[Set mReversing, mStarted=true]
    C --> D[mLastFrameTime = -1, mStartTime = -1]
    D --> E[addAnimationCallback to AnimationHandler]
    E --> F{startDelay == 0 OR seeked?}
    F -->|Yes| G[startAnimation]
    F -->|No| H[Wait for delay to elapse]
    G --> I[initAnimation -- init all PropertyValuesHolders]
    I --> J[mRunning = true]
    J --> K[notifyStartListeners]
    K --> L[setCurrentPlayTime 0]
    L --> M[animateValue with fraction 0]
    M --> N[Return -- first frame will come via Choreographer]
```

Key implementation detail -- `addAnimationCallback(0)` (line 1158) calls
through to `AnimationHandler.addAnimationFrameCallback()`, which:

1. Adds this ValueAnimator to the `mAnimationCallbacks` list
2. If this is the first callback, posts `mFrameCallback` to Choreographer
3. If there is a delay, stores the delay start time in `mDelayedCallbackStartTime`

### 14.3.11 The animateBasedOnTime() Algorithm

This method (lines 1430-1455) is called each frame and converts wall-clock
time to an animation fraction:

```
// ValueAnimator.java, lines 1430-1455

boolean animateBasedOnTime(long currentTime) {
    boolean done = false;
    if (mRunning) {
        final long scaledDuration = getScaledDuration();
        final float fraction = scaledDuration > 0 ?
                (float)(currentTime - mStartTime) / scaledDuration : 1f;
        final float lastFraction = mOverallFraction;
        final boolean newIteration = (int) fraction > (int) lastFraction;
        final boolean lastIterationFinished = (fraction >= mRepeatCount + 1) &&
                (mRepeatCount != INFINITE);
        if (scaledDuration == 0) {
            done = true;
        } else if (newIteration && !lastIterationFinished) {
            notifyListeners(AnimatorCaller.ON_REPEAT, false);
        } else if (lastIterationFinished) {
            done = true;
        }
        mOverallFraction = clampFraction(fraction);
        float currentIterationFraction = getCurrentIterationFraction(
                mOverallFraction, mReversing);
        animateValue(currentIterationFraction);
    }
    return done;
}
```

Note how `getScaledDuration()` applies the system-wide duration scale:
```
private long getScaledDuration() {
    return (long)(mDuration * resolveDurationScale());
}
```

### 14.3.12 Start-Time Correction and the Removed Commit Hook

Through Android 16, `ValueAnimator` registered a per-animator commit callback
(`commitAnimationFrame`) on Choreographer's `CALLBACK_COMMIT` phase, guarded by
an `mStartTimeCommitted` flag.  Its job was to nudge `mStartTime` forward when
heavy layout work delayed the first frame of an animation. This stopped the
animation from "jumping" ahead to a later position once it finally ran.

In Android 17 this hook is **removed**. `ValueAnimator` no longer has
`commitAnimationFrame` or `mStartTimeCommitted`. `AnimationHandler` no
longer posts commit callbacks for its registered animators. Compare the
`doAnimationFrame()` body in §14.3.17: it dispatches frame callbacks and
nothing else.

The `CALLBACK_COMMIT` phase still exists on Choreographer
(`frameworks/base/core/java/android/view/Choreographer.java`, line 377). The
documentation still says that it reports a better frame-start estimate after
traversal (lines 368-377). In the current tree, its in-platform users are Shell
components (`PipTaskOrganizer`, `SplashScreenExitAnimationUtils`) plus
`ActivityThread` and `AutofillManager`. The view hierarchy is not a user, and
the property-animation framework is no longer a user.

`ValueAnimator` still tracks `mLastFrameTime` (line 171) for first-frame
detection and start-delay handling. The explicit start-time fudge that the old
commit callback performed is gone.

### 14.3.13 Duration Scale and Accessibility

The system-wide `sDurationScale` is modified by three settings:

1. **Developer Options > Animator duration scale**: the picker offers
   "Animation off" (0), 0.5x, 1x, 1.5x, 2x, 5x and 10x
   (`frameworks/base/packages/SettingsLib/res/values/arrays.xml:377-396`)
2. **Battery Saver mode**: May set scale to 0 to disable all animations
3. **Programmatic**: `ValueAnimator.setDurationScale()` (hidden API)

When `sDurationScale` is 0, `areAnimatorsEnabled()` returns false, and
animations complete instantly.  This is critical for:

- Accessibility testing (verifying UI works without animations)
- Performance testing (removing animation overhead)
- Battery conservation

Applications can listen for scale changes:

```java
ValueAnimator.registerDurationScaleChangeListener(scale -> {
    // Adjust behavior when animation scale changes
    if (scale == 0) {
        // Animations are disabled
    }
});
```

### 14.3.14 ObjectAnimator AutoCancel

When `mAutoCancel` is true, starting an ObjectAnimator automatically cancels
any running ObjectAnimator targeting the same object and property:

```java
ObjectAnimator anim = ObjectAnimator.ofFloat(view, "alpha", 1f);
anim.setAutoCancel(true);
anim.start();
// Starting another alpha animation on the same view
// will cancel the first one automatically
```

`ViewPropertyAnimator` achieves a similar effect. Each new
`view.animate().alpha()` call cancels the previous alpha animation. It uses
its own mechanism for this. It uses a bare `ValueAnimator`, so autoCancel
never applies. Instead, the three-argument `animatePropertyBy()` walks `mAnimatorMap` of
`PropertyBundle` entries and cancels any running animator that touches the
same property (`ViewPropertyAnimator.java`, lines 952-974).

### 14.3.15 StateListAnimator

`StateListAnimator` maps view states (pressed, focused, selected, etc.) to
`Animator` objects, enabling state-driven animations.  It is commonly used
for Material Design elevation changes:

```xml
<selector>
    <item android:state_pressed="true">
        <objectAnimator android:propertyName="translationZ"
            android:duration="100" android:valueTo="6dp"/>
    </item>
    <item>
        <objectAnimator android:propertyName="translationZ"
            android:duration="100" android:valueTo="0dp"/>
    </item>
</selector>
```

### 14.3.16 Property Animation File Summary

| File | Purpose |
|---|---|
| `Animator.java` | Abstract base for all animators |
| `ValueAnimator.java` | Core timing engine |
| `ObjectAnimator.java` | Property-targeting animator |
| `AnimatorSet.java` | Multi-animator orchestration |
| `PropertyValuesHolder.java` | Per-property value management |
| `AnimationHandler.java` | Frame callback manager |
| `AnimationLeakDetector.java` | Long-running callback leak detection |
| `Keyframe.java` | Single time/value pair |
| `KeyframeSet.java` | Ordered keyframe collection |
| `FloatKeyframeSet.java` | Optimized float keyframes |
| `IntKeyframeSet.java` | Optimized int keyframes |
| `PathKeyframes.java` | Path-based keyframes |
| `ArgbEvaluator.java` | Color interpolation |
| `FloatEvaluator.java` | Float interpolation |
| `IntEvaluator.java` | Integer interpolation |
| `PointFEvaluator.java` | PointF interpolation |
| `RectEvaluator.java` | Rect interpolation |
| `LayoutTransition.java` | ViewGroup layout change animation |
| `AnimatorInflater.java` | XML resource loading |
| `TimeAnimator.java` | Raw frame timing |
| `RevealAnimator.java` | Circular reveal support |
| `StateListAnimator.java` | State-driven animations |
| `TypeConverter.java` | Type conversion support |
| `BidirectionalTypeConverter.java` | Two-way conversion |

### 14.3.17 AnimationHandler.doAnimationFrame() Deep Dive

The per-frame animation dispatch (lines 390-409) is the core of the
animation loop.  In Android 17 it has been simplified -- it dispatches each
due frame callback and optionally runs leak detection:

```
// AnimationHandler.java, lines 390-409

private void doAnimationFrame(long frameTime) {
    long currentTime = SystemClock.uptimeMillis();
    final int size = mAnimationCallbacks.size();
    for (int i = 0; i < size; i++) {
        final AnimationFrameCallback callback = mAnimationCallbacks.get(i);
        if (callback == null) {
            continue;
        }
        if (isCallbackDue(callback, currentTime)) {
            if (mLeakDetector != null) {
                mLeakDetector.detectLeaks(callback, frameTime);
            } else {
                callback.doAnimationFrame(frameTime);
            }
        }
    }
    cleanUpList();
}
```

Key details:

1. **Null checking**: Callbacks may be nulled out by `removeCallback()` while
   iterating.  The list is cleaned up at the end.
2. **Delay checking**: `isCallbackDue()` checks if the start delay has elapsed
   by comparing against `mDelayedCallbackStartTime`.
3. **No more commit callback**: Earlier releases posted a commit callback per
   animator here (for the start-time jank compensation of §14.3.12).  That
   path is gone in Android 17 -- the loop ends after invoking `doAnimationFrame`
   on each due callback (either directly or through `AnimationLeakDetector`).

### 14.3.18 AnimationFrameCallbackProvider

The `AnimationHandler` uses a pluggable callback provider for its timing
source.  In Android 17 the `AnimationFrameCallbackProvider` interface was
trimmed to three methods and moved from `FrameCallback` to `VsyncCallback`.
The `postCommitCallback` and `getFrameTime` members
were dropped along with the commit hook of §14.3.12.  The default
implementation wraps Choreographer:

```java
// frameworks/base/core/java/android/animation/AnimationHandler.java, lines 488-506

private class MyFrameCallbackProvider implements AnimationFrameCallbackProvider {
    final Choreographer mChoreographer = Choreographer.getInstance();

    @Override
    public void postVsyncCallback(Choreographer.VsyncCallback callback) {
        mChoreographer.postVsyncCallback(callback);
    }

    @Override
    public long getFrameDelay() {
        return Choreographer.getFrameDelay();
    }

    @Override
    public void setFrameDelay(long delay) {
        Choreographer.setFrameDelay(delay);
    }
}

// The interface itself (lines 542-546):
public interface AnimationFrameCallbackProvider {
    void postVsyncCallback(Choreographer.VsyncCallback callback);
    long getFrameDelay();
    void setFrameDelay(long delay);
}
```

For testing, a custom provider can replace Choreographer with a manual
clock, enabling deterministic animation testing.

### 14.3.19 Auto-Cancel in AnimationHandler

When a new `ObjectAnimator` starts with `setAutoCancel(true)`,
`AnimationHandler.autoCancelBasedOn()` (line 451) scans all running
callbacks. It cancels any `ObjectAnimator` that targets the same property
on the same object:

```
// AnimationHandler.java, lines 451-461

void autoCancelBasedOn(ObjectAnimator objectAnimator) {
    for (int i = mAnimationCallbacks.size() - 1; i >= 0; i--) {
        AnimationFrameCallback cb = mAnimationCallbacks.get(i);
        if (cb == null) {
            continue;
        }
        if (objectAnimator.shouldAutoCancel(cb)) {
            ((Animator) mAnimationCallbacks.get(i)).cancel();
        }
    }
}
```

This prevents the common bug of multiple conflicting animators competing
to set the same property.

### 14.3.20 AnimatorSet Node and Event System

AnimatorSet uses an internal `Node` class to represent each child animator
in the dependency graph.  The `Builder` API constructs relationships between
nodes:

```java
// AnimatorSet internal structure
class Node implements Cloneable {
    Animator mAnimation;
    ArrayList<Node> mChildNodes = null;
    boolean mEnded = false;
    ArrayList<Node> mSiblings;       // "with" relationships
    ArrayList<Node> mParents;        // "after" dependencies
}

class AnimationEvent {
    static final int ANIMATION_START = 0;
    static final int ANIMATION_DELAY_ENDED = 1;
    static final int ANIMATION_END = 2;
    Node mNode;
    int mEvent;
}
```

The `mEvents` list contains all start and end events sorted by time.
During animation, AnimatorSet walks this list and triggers events as their
times arrive.

```mermaid
graph TD
    subgraph "AnimatorSet Internal Graph"
        R[Root Node - delay animator]
        R --> A[Node A - fadeIn]
        R --> B[Node B - moveRight]
        A --> C[Node C - scaleUp - after A]
        B --> C
        C --> D[Node D - colorChange - after C]
    end

    subgraph "Events Timeline"
        E1["t=0: A start, B start"] --> E2["t=300ms: A end"]
        E2 --> E3["t=300ms: C start"]
        E3 --> E4["t=500ms: B end"]
        E4 --> E5["t=600ms: C end"]
        E5 --> E6["t=600ms: D start"]
        E6 --> E7["t=900ms: D end"]
    end
```

### 14.3.21 LayoutTransition

`LayoutTransition` (part of `android.animation`) provides automatic
animations when views are added to or removed from a ViewGroup.  It defines
five animation types:

| Constant | When | Default Animation |
|---|---|---|
| `APPEARING` | View becomes visible | Fade in (alpha 0 to 1) |
| `DISAPPEARING` | View becomes invisible | Fade out (alpha 1 to 0) |
| `CHANGE_APPEARING` | Others move to make room | Bounds change |
| `CHANGE_DISAPPEARING` | Others fill gap | Bounds change |
| `CHANGING` | Layout change without add/remove | Bounds change |

By default, `DISAPPEARING` and `CHANGE_APPEARING` begin immediately;
`APPEARING` and `CHANGE_DISAPPEARING` begin after the default duration,
creating a natural sequencing effect.

### 14.3.22 Trace Naming and Animation Leak Detection

Android 17 QPR2 adds animator trace-name APIs and frame-callback leak detection
to help diagnose runaway animators in Perfetto traces.

- **Explicit trace labels**: `ValueAnimator.setTraceName(@Nullable String)`
  (`ValueAnimator.java:1403-1405`) sets a custom async trace slice name instead
  of `"animator"`.  `ViewPropertyAnimator.startAnimation()`
  (`ViewPropertyAnimator.java:879-881`) sets this label automatically when
  tracing is active.  `ValueAnimator.setIsTraceNameRequired(boolean)`
  (`ValueAnimator.java:422-424`) lets a process log `Log.wtf` if an unnamed
  animator starts (`ValueAnimator.java:1132-1135`).  SystemUI wires that check
  behind `com.android.systemui.enforce_value_animator_trace_name`
  (`SystemUIApplicationImpl.java:184-186`), which defaults to off in `cp4a`.
- **`AnimationLeakDetector`**: `AnimationHandler` instantiates
  `AnimationLeakDetector` (`frameworks/base/core/java/android/animation/AnimationLeakDetector.java`)
  when `android.view.flags.Flags.animationLeakDetection()` or
  `persist.debug.animation_leaks.force_enable` is true (`AnimationHandler.java:59-61`,
  `AnimationLeakDetector.java:122-125`).  The `animation_leak_detection` flag is enabled in `trunk_staging`, not in
  `cp4a`.  A callback that runs consecutively past `LEAK_THRESHOLD_MS` (one
  hour default) triggers detection.  That threshold is overridable via
  `persist.debug.animation_leaks.threshold_ms`.  When crossed, `detectLeaks()`
  (`AnimationLeakDetector.java:176-214`) logs `Log.wtf` once and emits a
  `[leak?]` trace section.  Setting
  `persist.debug.animation_leaks.callstacks` to `true` caches start call stacks
  for leaked callbacks (`AnimationLeakDetector.java:80-81, 144-148`).

---

## 14.4 Transition Framework

### 14.4.1 Overview

The Transition Framework (API 19+) automates the detection of property changes
between two states of a view hierarchy ("scenes") and creates appropriate
animations.  Rather than manually calculating from/to values, developers
describe **what** to transition and the framework figures out **how**.

Source directory:
`frameworks/base/core/java/android/transition/` (33 files)

### 14.4.2 Core Concepts

```mermaid
graph TD
    A[Scene A - Start State] --> B[TransitionManager.go or beginDelayedTransition]
    B --> C[Capture Start Values]
    C --> D[Apply Scene Change]
    D --> E[Capture End Values]
    E --> F[Diff Start vs End]
    F --> G[Create Animators for differences]
    G --> H[Run Animations]
    H --> I[Scene B - End State]
```

### 14.4.3 Transition Base Class

`Transition.java` is the abstract base.  Each subclass must
implement two abstract methods and normally overrides a third:

1. `captureStartValues(TransitionValues)` (abstract) -- Record property values before the scene change
2. `captureEndValues(TransitionValues)` (abstract) -- Record property values after the scene change
3. `createAnimator(ViewGroup, TransitionValues, TransitionValues)` -- Return an `Animator` for the detected change. This one is a concrete method whose default body returns null (line 482). As a result, a transition that overrides nothing simply animates nothing

For Ravenwood host-side testing, Android 17 QPR2 annotates `Transition`
(`Transition.java:124-126`) with `@RavenwoodKeepPartialClass` and
`@RavenwoodKeepStaticInitializer`.  Core subclasses (`Fade`, `ChangeBounds`, and
`TransitionSet`) and the companion `TransitionManager` carry
`@RavenwoodKeepPartialClass` as well (`Fade.java:61-63`,
`ChangeBounds.java:56-58`, `TransitionSet.java:56-57`,
`TransitionManager.java:68-70`).  This exposes the bare minimum needed for
activity startup in host tests, while
`frameworks/base/ravenwood/texts/ravenwood-framework-policies.txt:102` still
keeps `package android.transition throw` globally.

`TransitionValues` is a simple holder:

```java
public class TransitionValues {
    public View view;
    public final Map<String, Object> values = new ArrayMap<>();
}
```

### 14.4.4 Built-in Transitions

```mermaid
classDiagram
    class Transition {
        <<abstract>>
        +captureStartValues(TransitionValues)*
        +captureEndValues(TransitionValues)*
        +createAnimator(ViewGroup, TransitionValues, TransitionValues) Animator
        +setDuration(long) Transition
        +setInterpolator(TimeInterpolator) Transition
        +addTarget(View) Transition
        +excludeTarget(View, boolean) Transition
    }
    class Visibility {
        <<abstract>>
        +onAppear(ViewGroup, View, TransitionValues, TransitionValues) Animator
        +onDisappear(ViewGroup, View, TransitionValues, TransitionValues) Animator
    }
    class Fade {
        +IN : int
        +OUT : int
    }
    class Slide
    class Explode
    class ChangeBounds {
        -PROPNAME_BOUNDS
        -PROPNAME_CLIP
        -PROPNAME_PARENT
    }
    class ChangeTransform
    class ChangeClipBounds
    class ChangeImageTransform
    class ChangeScroll
    class Crossfade
    class Recolor
    class Rotate
    class TransitionSet {
        +ORDERING_TOGETHER : int
        +ORDERING_SEQUENTIAL : int
        +addTransition(Transition) TransitionSet
    }
    class AutoTransition

    Transition <|-- Visibility
    Transition <|-- ChangeBounds
    Transition <|-- ChangeTransform
    Transition <|-- ChangeClipBounds
    Transition <|-- ChangeImageTransform
    Transition <|-- ChangeScroll
    Transition <|-- Crossfade
    Transition <|-- Recolor
    Transition <|-- Rotate
    Transition <|-- TransitionSet
    Visibility <|-- Fade
    Visibility <|-- Slide
    Visibility <|-- Explode
    TransitionSet <|-- AutoTransition
```

### 14.4.5 ChangeBounds

`ChangeBounds` (the most complex built-in transition) captures five
properties:

```
// frameworks/base/core/java/android/transition/ChangeBounds.java, lines 61-65

private static final String PROPNAME_BOUNDS = "android:changeBounds:bounds";
private static final String PROPNAME_CLIP = "android:changeBounds:clip";
private static final String PROPNAME_PARENT = "android:changeBounds:parent";
private static final String PROPNAME_WINDOW_X = "android:changeBounds:windowX";
private static final String PROPNAME_WINDOW_Y = "android:changeBounds:windowY";
```

It creates an `AnimatorSet` that animates view bounds using `ObjectAnimator`
on custom `Property` objects (`TOP_LEFT_PROPERTY`, `BOTTOM_RIGHT_PROPERTY`)
which internally call `View.setLeft()`, `View.setTop()`, etc.

### 14.4.6 Fade

`Fade` extends `Visibility` to animate alpha changes:

```
// frameworks/base/core/java/android/transition/Fade.java, lines 63-90

public class Fade extends Visibility {
    static final String PROPNAME_TRANSITION_ALPHA = "android:fade:transitionAlpha";
    public static final int IN = Visibility.MODE_IN;
    public static final int OUT = Visibility.MODE_OUT;
    ...
}
```

The `Visibility` base class detects whether a view appeared (became
`VISIBLE` or was added) or disappeared (became `GONE`/`INVISIBLE` or was
removed).  For disappearing views, it uses
`ViewGroupOverlay` to keep the view visible during the fade-out.

### 14.4.7 TransitionManager

`TransitionManager` is the entry point for running transitions.
The most common API:

```java
// In-place transition on current hierarchy
TransitionManager.beginDelayedTransition(viewGroup, new AutoTransition());
// ... modify views ...
// Framework captures end values on next layout pass and runs animations
```

The default transition is `AutoTransition`, which is a `TransitionSet`
containing `Fade(OUT)`, `ChangeBounds`, and `Fade(IN)` in sequence.

### 14.4.8 Scene

`Scene` represents a snapshot of a view hierarchy.  It can be created from
a layout resource or captured from the current state:

```java
Scene scene = Scene.getSceneForLayout(sceneRoot, R.layout.scene_b, context);
TransitionManager.go(scene, new ChangeBounds());
```

### 14.4.9 Transition Matching Algorithm

A critical aspect of the Transition Framework is how it matches views between
the start and end states.  The `Transition` class defines four match
strategies, applied in a configurable order:

```
// frameworks/base/core/java/android/transition/Transition.java, lines 135-169

public static final int MATCH_INSTANCE = 0x1;   // Same View object
public static final int MATCH_NAME = 0x2;        // Same transitionName
public static final int MATCH_ID = 0x3;           // Same view ID
public static final int MATCH_ITEM_ID = 0x4;      // Same adapter item ID

private static final int[] DEFAULT_MATCH_ORDER = {
    MATCH_NAME,
    MATCH_INSTANCE,
    MATCH_ID,
    MATCH_ITEM_ID,
};
```

The default order is: transition name first, then instance, then ID, then
item ID.  This order matters. This is because a view in the start state is matched with a view in the end
state. After that, both views are removed from the pool of unmatched views.

#### Transition View Matching Flow

```mermaid
flowchart TD
    A[Start: Collect all start views] --> B[End: Collect all end views]
    B --> C[Match by MATCH_NAME]
    C --> D[Match by MATCH_INSTANCE]
    D --> E[Match by MATCH_ID]
    E --> F[Match by MATCH_ITEM_ID]
    F --> G[Remaining unmatched start views -> appeared/disappeared]
    G --> H[Create animators for each matched pair]
```

### 14.4.10 Transition Internal State

The `Transition` base class maintains extensive internal state (lines 183-256):

```
// Transition.java, lines 183-256 (key fields)

private String mName = getClass().getName();
long mStartDelay = -1;
long mDuration = -1;
TimeInterpolator mInterpolator = null;
ArrayList<Integer> mTargetIds = new ArrayList<>();
ArrayList<View> mTargets = new ArrayList<>();
ArrayList<String> mTargetNames = null;
ArrayList<Class> mTargetTypes = null;
// ... exclude lists ...
private TransitionValuesMaps mStartValues = new TransitionValuesMaps();
private TransitionValuesMaps mEndValues = new TransitionValuesMaps();
TransitionSet mParent = null;
int[] mMatchOrder = DEFAULT_MATCH_ORDER;
ArrayList<Animator> mCurrentAnimators = new ArrayList<>();
TransitionPropagation mPropagation;
EpicenterCallback mEpicenterCallback;
PathMotion mPathMotion = STRAIGHT_PATH_MOTION;
```

Note that duration, startDelay, and interpolator all default to -1/null,
which means "use the animator's own values."  Only if explicitly set on the
Transition will they override the child animators.

### 14.4.11 The TransitionValues Container

For each view, `captureStartValues()` and `captureEndValues()` populate a
`TransitionValues` map.  The convention is to use fully-qualified keys:

```java
// In ChangeBounds:
private static final String PROPNAME_BOUNDS = "android:changeBounds:bounds";
private static final String PROPNAME_CLIP = "android:changeBounds:clip";
private static final String PROPNAME_PARENT = "android:changeBounds:parent";
private static final String PROPNAME_WINDOW_X = "android:changeBounds:windowX";
private static final String PROPNAME_WINDOW_Y = "android:changeBounds:windowY";
```

This namespacing prevents collisions when multiple transitions capture
values for the same view.

### 14.4.12 TransitionSet Ordering

`TransitionSet` can run child transitions together or sequentially:

```java
// Together (default) - all children run simultaneously
TransitionSet set = new TransitionSet();
set.setOrdering(TransitionSet.ORDERING_TOGETHER);
set.addTransition(new Fade(Fade.OUT));
set.addTransition(new ChangeBounds());
set.addTransition(new Fade(Fade.IN));

// Sequential - children run one after another
TransitionSet seq = new TransitionSet();
seq.setOrdering(TransitionSet.ORDERING_SEQUENTIAL);
seq.addTransition(new Fade(Fade.OUT));   // First: fade out
seq.addTransition(new ChangeBounds());    // Then: move
seq.addTransition(new Fade(Fade.IN));     // Finally: fade in
```

`AutoTransition` is a pre-built sequential TransitionSet:
```java
// AutoTransition = Fade(OUT) -> ChangeBounds -> Fade(IN) (sequential)
public class AutoTransition extends TransitionSet {
    public AutoTransition() {
        setOrdering(ORDERING_SEQUENTIAL);
        addTransition(new Fade(Fade.OUT));
        addTransition(new ChangeBounds());
        addTransition(new Fade(Fade.IN));
    }
}
```

### 14.4.13 Target Filtering

Transitions can be targeted to specific views:

```java
transition.addTarget(R.id.my_view);           // By ID
transition.addTarget("hero_image");            // By transition name
transition.addTarget(TextView.class);          // By class
transition.addTarget(specificView);             // By instance

transition.excludeTarget(R.id.toolbar, true);  // Exclude by ID
transition.excludeTarget(Button.class, true);  // Exclude by class
transition.excludeChildren(R.id.list, true);   // Exclude subtree
```

When no targets are specified, the transition operates on all views in
the scene root.

### 14.4.14 Explode and Slide

`Explode` extends `Visibility` and moves views outward from (or inward to)
an epicenter point.  It uses `CircularPropagation` to stagger the animations
so views further from the center start later:

```mermaid
graph TD
    subgraph "Explode Transition"
        CENTER[Epicenter] --> A[View A - short delay]
        CENTER --> B[View B - medium delay]
        CENTER --> C[View C - long delay]
        CENTER --> D[View D - longest delay]
    end
```

`Slide` moves views from/to a specified edge (top, bottom, left, right)
and uses `SidePropagation` to create a wave effect.

### 14.4.15 Propagation and Motion Paths

**TransitionPropagation** controls the order in which targets animate during
a transition.  Built-in propagations:

- `CircularPropagation` -- Radiates from a center point (used by `Explode`)
- `SidePropagation` -- Propagates from an edge (used by `Slide`)

**PathMotion** controls the path that animated properties follow:

- `ArcMotion` -- Curved arc between start and end positions
- `PatternPathMotion` -- Custom path pattern

### 14.4.16 Transition Framework Architecture

```mermaid
sequenceDiagram
    participant App
    participant TM as TransitionManager
    participant T as Transition
    participant VG as ViewGroup
    participant VTO as ViewTreeObserver

    App->>TM: beginDelayedTransition(viewGroup, transition)
    TM->>T: captureStartValues() for all target views
    TM->>VTO: addOnPreDrawListener
    App->>VG: modify views (add, remove, change properties)
    Note over VG: Layout pass happens
    VTO->>TM: onPreDraw callback
    TM->>T: captureEndValues() for all target views
    TM->>T: createAnimators() - diff start vs end
    T-->>TM: List of Animator objects
    TM->>TM: runAnimators()
    Note over TM: Animations play on UI thread
```

---

## 14.5 Activity Transitions

### 14.5.1 Overview

Activity transitions (API 21+) extend the Transition Framework across
activity boundaries, enabling shared element animations between activities
or fragments.  The system coordinates the capture and transfer of shared
element state between the calling and called activities.

Key source files:

- `frameworks/base/core/java/android/app/ActivityOptions.java`
- `frameworks/base/core/java/android/app/ActivityTransitionCoordinator.java`
- `frameworks/base/core/java/android/app/EnterTransitionCoordinator.java`
- `frameworks/base/core/java/android/app/ExitTransitionCoordinator.java`

### 14.5.2 Transition Types

An activity transition comprises up to four independent animations:

```mermaid
graph LR
    subgraph "Calling Activity (Exit)"
        A[Exit Transition] --> B[Shared Element Exit]
    end
    subgraph "Called Activity (Enter)"
        C[Enter Transition] --> D[Shared Element Enter]
    end
    A -.->|coordinates| C
    B -.->|shared state transfer| D
```

| Animation | Default | Purpose |
|---|---|---|
| Exit Transition | null (no animation) | Non-shared views in calling activity |
| Enter Transition | `@android:transition/fade` (`Fade`) | Non-shared views in called activity |
| Shared Element Exit | `@android:transition/move` (`ChangeBounds` + `ChangeTransform` + `ChangeClipBounds` + `ChangeImageTransform`) | Shared elements leaving |
| Shared Element Enter | `@android:transition/move` (`ChangeBounds` + `ChangeTransform` + `ChangeClipBounds` + `ChangeImageTransform`) | Shared elements arriving |
| Return Transition | Reverse of Enter | Going back |
| Reenter Transition | Reverse of Exit | Returning to calling |

The Material themes
(`frameworks/base/core/res/res/values/themes_material.xml`) set
`windowEnterTransition` to `@transition/fade` but leave
`windowExitTransition` unset, which is why the effective defaults above
are asymmetric.

### 14.5.3 Shared Element Coordination

The system transfers shared element state through a `Bundle` containing:

1. View name (the `transitionName`)
2. Screen position and size
3. Bitmap snapshot (for cross-process transfers)
4. View-specific extras (e.g., `ImageView` scale type and matrix)

```mermaid
sequenceDiagram
    participant CallingAct as Calling Activity
    participant WM as WindowManager
    participant CalledAct as Called Activity

    CallingAct->>CallingAct: captureSharedElementState()
    CallingAct->>WM: startActivity with ActivityOptions
    Note over WM: Bundle with shared element state
    WM->>CalledAct: onCreate with shared element bundle
    CalledAct->>CalledAct: postponeEnterTransition()
    Note over CalledAct: Load data, set up views
    CalledAct->>CalledAct: startPostponedEnterTransition()
    CalledAct->>CalledAct: mapSharedElements()
    CalledAct->>CalledAct: Create enter transition animators
    Note over CalledAct: Shared elements animate from<br/>calling position to final position
```

### 14.5.4 Shared Element Return Animation Detail

When the user presses back, the shared element return animation reverses
the enter animation.  The system handles this automatically, but developers
can customize it:

```java
// Override default return shared element transition
getWindow().setSharedElementReturnTransition(
    new TransitionSet()
        .addTransition(new ChangeBounds().setDuration(300))
        .addTransition(new ChangeTransform())
        .addTransition(new ChangeImageTransform())
);
```

The return animation captures the current state of shared elements in the
called activity and animates them back to their position in the calling
activity.  This requires the calling activity to still be alive (not
destroyed), which is usually the case for standard back navigation.

### 14.5.5 Transition Fragment Integration

Fragments use the same shared element mechanism but with additional
complexity for fragment-to-fragment transitions:

```java
Fragment fragmentB = new DetailFragment();
fragmentB.setSharedElementEnterTransition(new ChangeTransform());

getSupportFragmentManager()
    .beginTransaction()
    .addSharedElement(sharedImageView, "hero_image")
    .replace(R.id.container, fragmentB)
    .addToBackStack(null)
    .commit();
```

The FragmentManager coordinates with the Transition Framework to capture
shared element state before and after the fragment swap.

### 14.5.6 ActivityOptions Animation Types

`ActivityOptions` defines numerous animation styles through constants
(`frameworks/base/core/java/android/app/ActivityOptions.java`, lines 515-551).
The table below lists a subset. The gaps in the value column correspond to
constants the table omits (`ANIM_DEFAULT` = 6, `ANIM_LAUNCH_TASK_BEHIND` = 7,
`ANIM_CUSTOM_IN_PLACE` = 10, `ANIM_REMOTE_ANIMATION` = 13). Only values
8 and 9 are genuinely unused:

| Constant | Value | Description |
|---|---|---|
| `ANIM_NONE` | 0 | No animation |
| `ANIM_CUSTOM` | 1 | Custom window animation resource |
| `ANIM_SCALE_UP` | 2 | Scale up from a rect |
| `ANIM_THUMBNAIL_SCALE_UP` | 3 | Scale up from a thumbnail |
| `ANIM_THUMBNAIL_SCALE_DOWN` | 4 | Scale down to a thumbnail |
| `ANIM_SCENE_TRANSITION` | 5 | Shared element scene transition |
| `ANIM_CLIP_REVEAL` | 11 | Circular reveal clip |
| `ANIM_OPEN_CROSS_PROFILE_APPS` | 12 | Cross-profile app launch |
| `ANIM_FROM_STYLE` | 14 | From window animation style |

### 14.5.7 ActivityTransitionCoordinator

The `ActivityTransitionCoordinator` manages the
complex handoff of shared element state between activities.  It handles:

1. **View mapping**: Matching shared element names between activities
2. **State capture**: Recording position, size, visibility, and appearance
3. **Thumbnail generation**: Creating bitmap snapshots for cross-process transfer
4. **Animation orchestration**: Coordinating enter/exit/shared element timing

```mermaid
classDiagram
    class ActivityTransitionCoordinator {
        <<abstract>>
        #ArrayList~String~ mAllSharedElementNames
        #ArrayList~View~ mSharedElements
        #ArrayList~String~ mSharedElementNames
        -Window mWindow
        #boolean mIsReturning
        +getDecor() ViewGroup
        +getAcceptedNames() ArrayList
        +getMappedNames() ArrayList
    }
    class ExitTransitionCoordinator {
        +startExit()
        +startExit(Activity)
        +stop(Activity)
    }
    class EnterTransitionCoordinator {
        +viewsReady(ArrayMap)
        +forceViewsToAppear()
    }

    ActivityTransitionCoordinator <|-- ExitTransitionCoordinator
    ActivityTransitionCoordinator <|-- EnterTransitionCoordinator
```

### 14.5.8 Postponed Enter Transition

Activities can postpone their enter transition until data is loaded:

```java
// In called Activity's onCreate:
postponeEnterTransition();

// After data is loaded and views are ready:
imageView.getViewTreeObserver().addOnPreDrawListener(
    new ViewTreeObserver.OnPreDrawListener() {
        @Override
        public boolean onPreDraw() {
            imageView.getViewTreeObserver().removeOnPreDrawListener(this);
            startPostponedEnterTransition();
            return true;
        }
    });
```

This is essential when shared elements depend on asynchronously loaded data
(e.g., images loaded from network).  Without postponement, the transition
would animate to/from the wrong position or size.

### 14.5.9 Return and Reenter Transitions

When navigating back, the transitions can be reversed or customized:

| Direction | Called Activity | Calling Activity |
|---|---|---|
| Forward | Enter Transition | Exit Transition |
| Forward shared | Shared Element Enter | Shared Element Exit |
| Return | Return Transition (default: reverse of Enter) | Reenter Transition (default: reverse of Exit) |
| Return shared | Shared Element Return (default: reverse of Enter) | |

Setting explicit return transitions enables asymmetric animations:

```java
// In the called Activity:
getWindow().setReturnTransition(new Slide(Gravity.BOTTOM));
// On back, slides down instead of reversing the enter
```

---

## 14.6 Window Manager Animations

### 14.6.1 Overview

The Window Manager (WM) in system_server orchestrates animations for
window-level operations: app launches, task switches, screen rotation,
and more.  These run on dedicated animation threads, independent of the
application's UI thread.

Key source files in `frameworks/base/services/core/java/com/android/server/wm/`:

| File | Purpose |
|---|---|
| `WindowAnimator.java` | Per-frame animation dispatch |
| `SurfaceAnimator.java` | Leash-based surface animation |
| `SurfaceAnimationRunner.java` | Lock-free animation execution |
| `WindowAnimationSpec.java` | Wraps legacy `Animation` for surfaces |
| `LocalAnimationAdapter.java` | Adapter for local animations |
| `AnimationAdapter.java` | Interface for animation implementations |
| `WindowStateAnimator.java` | Per-window animation state |

### 14.6.2 SurfaceAnimator and the Leash Pattern

The `SurfaceAnimator` implements a key architectural pattern:
the **animation leash**.  Instead of directly animating a window's surface,
it creates a temporary parent surface (the "leash").  It reparents the
window's children onto the leash and hands the leash to the animation
system:

```
// frameworks/base/services/core/java/com/android/server/wm/SurfaceAnimator.java, lines 44-51

/**
 * A class that can run animations on objects that have a set of child surfaces.
 * We do this by reparenting all child surfaces of an object onto a new surface,
 * called the "Leash". The Leash gets attached in the surface hierarchy where
 * the children were attached to. We then hand off the Leash to the component
 * handling the animation, which is specified by the AnimationAdapter.
 */
```

```mermaid
graph TD
    subgraph "Before Animation"
        P1[Parent Surface] --> W1[Window Surface]
        W1 --> C1[Child 1]
        W1 --> C2[Child 2]
    end

    subgraph "During Animation"
        P2[Parent Surface] --> L[Animation Leash]
        L --> W2[Window Surface]
        W2 --> C3[Child 1]
        W2 --> C4[Child 2]
    end

    subgraph "After Animation"
        P3[Parent Surface] --> W3[Window Surface]
        W3 --> C5[Child 1]
        W3 --> C6[Child 2]
    end
```

This pattern prevents the animation from interfering with the window's
internal surface tree.  When the animation completes, children are
reparented back to their original parent and the leash is destroyed.

### 14.6.3 SurfaceAnimationRunner

`SurfaceAnimationRunner` executes animations **without holding
the WindowManager lock**.  This is critical for performance -- the WM lock
is heavily contended, and holding it during animation would cause jank:

```
// frameworks/base/services/core/java/com/android/server/wm/SurfaceAnimationRunner.java, lines 44-63

/**
 * Class to run animations without holding the window manager lock.
 */
class SurfaceAnimationRunner {
    ...
    private final Handler mAnimationThreadHandler = AnimationThread.getHandler();
    private final Handler mSurfaceAnimationHandler = SurfaceAnimationThread.getHandler();
    ...
}
```

It runs on `SurfaceAnimationThread` using `Choreographer.getInstance()` (line 96)
and a default `AnimationHandler` provider (lines 94, 97).  It posts
`CALLBACK_TRAVERSAL` callbacks via `mChoreographer.postVsyncCallback()` (line
224) to apply `SurfaceControl` transactions with the preferred frame timeline's
VSYNC ID (lines 229-238).

### 14.6.4 WindowAnimator

`WindowAnimator` is the per-frame dispatch coordinator.  It
schedules Choreographer callbacks and manages the overall animation state.
In Android 17 a `Choreographer.VsyncCallback` (`mAnimationVsyncCallback`)
drives the per-frame timing.  A boolean (`mAnimationFrameCallbackScheduled`)
tracks the scheduling state, not a stored `FrameCallback`:

```
// frameworks/base/services/core/java/com/android/server/wm/WindowAnimator.java, lines 47-72

public class WindowAnimator {
    final WindowManagerService mService;
    final Choreographer.VsyncCallback mAnimationVsyncCallback;
    long mCurrentTime;                       // time of current animation step
    private Choreographer mChoreographer;
    private boolean mAnimationFrameCallbackScheduled;
    ...
}
```

A callback is posted at vsync-app.  It then schedules the actual animation
tick at vsync-sf, so the work lands at the time the compositor expects it.

### 14.6.5 SurfaceAnimator.startAnimation() Flow

The `startAnimation()` method (lines 167-200) orchestrates the leash creation
and animation launch:

```
// SurfaceAnimator.java, lines 167-200

void startAnimation(@NonNull Transaction t, @NonNull AnimationAdapter anim, boolean hidden,
        @AnimationType int type,
        @Nullable OnAnimationFinishedCallback animationFinishedCallback,
        @Nullable Runnable animationCancelledCallback,
        @Nullable AnimationAdapter snapshotAnim) {
    cancelAnimation(t, true /* restarting */, true /* forwardCancel */);
    mAnimation = anim;
    mAnimationType = type;
    mSurfaceAnimationFinishedCallback = animationFinishedCallback;
    mAnimationCancelledCallback = animationCancelledCallback;
    final SurfaceControl surface = mAnimatable.getSurfaceControl();
    if (surface == null) {
        Slog.w(TAG, "Unable to start animation, surface is null or no children.");
        cancelAnimation();
        return;
    }
    if (mLeash == null) {
        mLeash = createAnimationLeash(mAnimatable, surface, t, type,
                mAnimatable.getSurfaceWidth(), mAnimatable.getSurfaceHeight(),
                0 /* x */, 0 /* y */, hidden, mService.mTransactionFactory);
        mAnimatable.onAnimationLeashCreated(t, mLeash);
    }
    mAnimatable.onLeashAnimationStarting(t, mLeash);
    mAnimation.startAnimation(mLeash, t, type, mInnerAnimationFinishedCallback);
    ...
}
```

Key steps:

1. **Cancel existing**: Any running animation is canceled first
2. **Null check**: If the surface has been destroyed, bail out
3. **Create leash**: A new surface is created and the original surface is reparented under it
4. **Notify animatable**: The container gets a chance to adjust the leash
5. **Start animation**: The `AnimationAdapter` takes control of the leash

### 14.6.6 Animation Transfer

When a window moves between containers (e.g., during a task stack change),
the animation needs to transfer to the new container without interruption.
`transferAnimation()` (line 268) handles this by moving the leash and
animation reference from one SurfaceAnimator to another.

### 14.6.7 Animation Types

SurfaceAnimator tracks the type of animation for proper cancellation and
priority handling:

| Type | Usage |
|---|---|
| `ANIMATION_TYPE_NONE` | No animation |
| `ANIMATION_TYPE_SCREEN_ROTATION` | Screen rotation animation |
| `ANIMATION_TYPE_DIMMER` | Dimmer fade in/out |
| `ANIMATION_TYPE_RECENTS` | Recents animation |
| `ANIMATION_TYPE_WINDOW_ANIMATION` | Window-level animation on a `WindowState` without animating the activity |
| `ANIMATION_TYPE_INSETS_CONTROL` | Leash handed to the client to drive the inset-causing system window |
| `ANIMATION_TYPE_TOKEN_TRANSFORM` | Animation on a non-app window token (e.g. a fixed rotation transform) |
| `ANIMATION_TYPE_STARTING_REVEAL` | Reveal animation for a starting (splash) window |
| `ANIMATION_TYPE_PREDICT_BACK` | Predictive-back gesture animation on a window container |
| `ANIMATION_TYPE_ALL` | Bitmask for all types |

### 14.6.8 WM Animation Architecture

```mermaid
graph TD
    subgraph "System Server"
        WMS[WindowManagerService] --> WA[WindowAnimator]
        WA --> SA[SurfaceAnimator]
        SA --> |creates leash| SAR[SurfaceAnimationRunner]
        SAR --> |"ValueAnimator (SfValueAnimator)"| SAT[SurfaceAnimationThread]
        SAT --> |SurfaceControl.Transaction| SF[SurfaceFlinger]
        SAR -.-> |pre-processing, finish callbacks| AT[AnimationThread]
    end

    subgraph "Animation Types"
        LA[LocalAnimationAdapter] --> |WindowAnimationSpec| SAR
        RA[RemoteAnimationAdapter] --> |cross-process| RP["Remote runner<br/>(app or Shell process)"]
    end
```

### 14.6.9 WM Server-Side Transition (Transition.java in wm/)

The WM's `Transition.java` (distinct from the framework's
`android.transition.Transition`) manages the server-side state machine for
shell transitions.  It tracks:

- Participating windows and tasks
- Transition type (open, close, change, etc.)
- Ready state and sync barriers
- Animation state for each participant

The `TransitionController` manages the lifecycle
of all active transitions and coordinates with the Shell process.

---

## 14.7 Shell Transition Animations

### 14.7.1 Overview

Shell Transitions (introduced in Android 12L) move transition animation
logic out of system_server and into the Shell process.  This architecture
gives the SystemUI/Shell process direct control over how windows animate,
enabling more sophisticated and customizable transitions.

Source directory:
`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/`
(42 files, plus a `tracing/` subpackage)

### 14.7.2 Architecture

```mermaid
sequenceDiagram
    participant App as Application
    participant WMCore as WM Core (system_server)
    participant TC as TransitionController
    participant Shell as Shell Process
    participant Trans as Transitions.java
    participant Handler as TransitionHandler
    participant SF as SurfaceFlinger

    App->>WMCore: startActivity / finish / etc
    WMCore->>TC: requestTransition
    TC->>TC: collect participating windows
    TC->>TC: sync window draws
    TC->>Shell: onTransitionReady(TransitionInfo)
    Shell->>Trans: dispatchTransition
    Trans->>Handler: startAnimation(TransitionInfo, SurfaceControl.Transaction)
    Handler->>Handler: create animations
    Handler->>SF: SurfaceControl.Transaction per frame
    Handler->>Trans: onTransitionFinished
    Trans->>WMCore: finishTransition
```

### 14.7.3 Transitions.java

`Transitions.java` is the central coordinator in the Shell
process.  It receives transition callbacks from the WindowManager core through
an inner `TransitionPlayerImpl extends ITransitionPlayer.Stub`; the outer class
itself implements `RemoteCallable` and the Shell command handler interface:

```
// frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/Transitions.java, line 158

public class Transitions implements RemoteCallable<Transitions>,
        ShellCommandHandler.ShellCommandActionHandler {
    ...
    // The Binder entry point is an inner class (line 2388):
    private class TransitionPlayerImpl extends ITransitionPlayer.Stub { ... }
}
```

It maintains an ordered list of `TransitionHandler` implementations and
dispatches each transition to the first handler that claims it.  Shell
transitions are unconditionally enabled (`ENABLE_SHELL_TRANSITIONS = true` at
`Transitions.java:169`), and legacy `isShellTransitionsEnabled` flag checks
have been removed.  `ITransitionPlayer.aidl`
(`frameworks/base/core/java/android/window/ITransitionPlayer.aidl:79-101`)
also carries starting-window Binder callbacks (`addStartingWindow`,
`removeStartingWindow`, `copySplashScreenView`, `onAppSplashScreenViewRemoved`,
and `onImeDrawnOnTask`) moved from `ITaskOrganizer`.

### 14.7.4 Handler Dispatch Chain

```mermaid
graph TD
    T[Transitions.java] --> A{MixedTransitionHandler?}
    A -->|yes| B[MixedTransitionHandler]
    A -->|no| C{KeyguardTransitionHandler?}
    C -->|yes| D[KeyguardTransitionHandler]
    C -->|no| E{PipTransition?}
    E -->|yes| F[PipTransition]
    E -->|no| G{RemoteTransitionHandler?}
    G -->|yes| H[RemoteTransitionHandler]
    G -->|no| I[DefaultTransitionHandler]
```

### 14.7.5 DefaultTransitionHandler

`DefaultTransitionHandler` handles the common cases: app
launches, task switches, and activity closes.  It loads window animations
from resources and applies them to `SurfaceControl` leashes:

```
// DefaultTransitionHandler.java (imports, lines 19-25)

static imports:
    ANIM_CLIP_REVEAL, ANIM_CUSTOM, ANIM_FROM_STYLE,
    ANIM_OPEN_CROSS_PROFILE_APPS, ANIM_SCALE_UP,
    ANIM_THUMBNAIL_SCALE_DOWN, ANIM_THUMBNAIL_SCALE_UP
```

It builds surface animations using `TransitionAnimationHelper.loadAttributeAnimation()`
to resolve the correct window animation resource based on transition type and
window configuration.

### 14.7.6 RemoteTransitionHandler

Allows third-party launchers and apps to provide custom transition animations
by registering `RemoteTransition` objects.  The Shell dispatches the transition
info and surface controls to the remote process, which runs the animation
and signals completion.

### 14.7.7 Mixed Transitions

`MixedTransitionHandler` handles cases where multiple transition types
overlap (e.g., pip + app launch).  It splits the transition into independent
parts and delegates each to the appropriate handler.

### 14.7.8 Transition Types and Flags

The Shell processes these transition types from WindowManager:

| Type Constant | Value | Description |
|---|---|---|
| `TRANSIT_OPEN` | 1 | An app window is opening |
| `TRANSIT_CLOSE` | 2 | An app window is closing |
| `TRANSIT_TO_FRONT` | 3 | Existing window brought to front |
| `TRANSIT_TO_BACK` | 4 | Window sent to back |
| `TRANSIT_CHANGE` | 6 | Window config change (resize, etc.) |
| `TRANSIT_KEYGUARD_OCCLUDE` | 8 | Keyguard being occluded |
| `TRANSIT_KEYGUARD_UNOCCLUDE` | 9 | Keyguard being unoccluded |
| `TRANSIT_SLEEP` | 12 | Device going to sleep |
| `TRANSIT_FIRST_CUSTOM` | 1000 | Start of custom transition range |

Each participant in a transition carries flags:

| Flag | Purpose |
|---|---|
| `FLAG_IS_WALLPAPER` | Participant is wallpaper |
| `FLAG_IS_DISPLAY` | Participant is the display |
| `FLAG_NO_ANIMATION` | Skip animation for this participant |
| `FLAG_TRANSLUCENT` | Participant is translucent |
| `FLAG_SHOW_WALLPAPER` | Wallpaper should be visible |
| `FLAG_FILLS_TASK` | Participant fills its task |
| `FLAG_IS_BEHIND_STARTING_WINDOW` | Behind a starting window |
| `FLAG_STARTING_WINDOW_TRANSFER_RECIPIENT` | Receiving a starting window |
| `FLAG_IN_TASK_WITH_EMBEDDED_ACTIVITY` | In a task with embedded activities |
| `FLAG_BACK_GESTURE_ANIMATED` | Being animated by back gesture |

### 14.7.9 TransitionAnimationHelper

`TransitionAnimationHelper` provides utility methods for loading and
configuring transition animations:

- `loadAttributeAnimation()` -- Loads the correct window animation from
  theme attributes based on transition type
- `getTransitionBackgroundColorIfSet()` -- Extracts backdrop color from
  animation attributes
- `isCoveredByOpaqueFullscreenChange()` -- Determines if a change is
  hidden behind a fullscreen opaque window (skip animation)

### 14.7.10 Shell Transition Lifecycle

```mermaid
stateDiagram-v2
    [*] --> Collecting: requestTransition
    Collecting --> Syncing: all participants identified
    Syncing --> Ready: all surfaces drawn
    Ready --> Dispatched: onTransitionReady sent to Shell
    Dispatched --> Animating: handler.startAnimation
    Animating --> Finishing: animations complete
    Finishing --> Merged: merged with next transition
    Finishing --> Done: finishTransition
    Done --> [*]

    Animating --> Aborted: new transition supersedes
    Aborted --> [*]
```

### 14.7.11 Screen Rotation

`ScreenRotationAnimation` handles the special case of device rotation.  It
captures a screenshot of the pre-rotation state and crossfades/rotates it
into the post-rotation state, coordinating with the display configuration
change.

### 14.7.12 Cross-Process Shared-Surface Transition Animation

Android adds a cross-process Shared-Surface Transition Animation framework under
`frameworks/base/core/java/android/window/sharedsurface/`.  It lets a client
process (such as a launcher) share a `SurfaceControl` canvas and animation curve
with Shell without moving custom UI into SystemUI.  The feature is gated by
`com.android.window.flags.shared_surface_transition_animation`
(`frameworks/base/core/java/android/window/flags/windowing_frontend.aconfig:468-472`),
which is `ENABLED` (`READ_WRITE`) in `trunk_staging`.

Clients participate through two registration paths:

- **Launch path (`ActivityOptions`)**: The launching app calls
  `ActivityOptions.setSharedSurfaceAnimationProvider(dispatcher, provider)`
  (`ActivityOptions.java:809-815`).  `SharedAnimationController`
  (`SharedAnimationController.java:41-60, 159-175`) bundles the pivot `IWindow`,
  `ISharedAnimationProvider`, and `SharedAnimationParams` into
  `SharedSurfaceAnimationInfo`.  `ActivityRecord` attaches that bundle to the
  collecting `Transition` (`Transition.java:1254, 2500`).
- **Close and return path (filter registry)**: `SharedAnimationController`
  queues providers before window attachment and registers them over
  `IWindowSession` (`Session.java:799-896`).  `Session` enforces
  `INTERNAL_SYSTEM_WINDOW` or `START_TASKS_FROM_RECENTS` and forwards to
  `WindowManagerService.mSharedSurfaceAnimationManager`
  (`WindowManagerService.java:1194, 1611`,
  `SharedSurfaceAnimationManager.java:39-60`).  When a task closes,
  `Transition.calculateAnimationOptionsForTaskTransition()` (`Transition.java:3991`)
  queries `getMatchFilterProviderIfExist()` to score matching filters and attach
  `SharedSurfaceProviderInfo`.

During transition playback in Shell, `SharedSurfaceTransitionHandler`
(`SharedSurfaceTransitionHandler.java:43-160`) allocates a `SurfaceControl`
canvas via `SharedAnimationState`.  It invokes
`ISharedAnimationProvider.createSurfaceHandler()`
(`ISharedAnimationProvider.aidl:24-27`) across Binder and waits up to 500 ms for
`ISharedAnimationReady.onHandlerReady()` (`ISharedAnimationReady.aidl:22-24`).
Shell then animates the task leash and shared surface using the interpolator,
SVG path, or spring definitions from `SharedAnimationParams`
(`SharedAnimationParams.aidl:22`, `SharedAnimationParams.java:45-205`).  On
completion, Shell signals `ISharedSurfaceHandler.onRemoveSharingSurface()`
(`ISharedSurfaceHandler.aidl:21-23`) and removes the canvas leash.

---

## 14.8 Predictive Back Animations

### 14.8.1 Overview

Predictive Back (Android 13+) provides real-time back gesture animations
that preview where the user will go before they commit the gesture.  The
Shell's back animation system drives these using `SurfaceControl`
transactions tied to gesture progress.

Source directory:
`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/back/`
(16 files)

### 14.8.2 Architecture

```mermaid
sequenceDiagram
    participant User as User Gesture
    participant EBG as SystemUI EdgeBackGestureHandler
    participant BAC as BackAnimationController
    participant Runner as BackAnimationRunner
    participant Anim as CrossActivityBackAnimation
    participant SF as SurfaceFlinger

    User->>EBG: Edge swipe from left/right
    EBG->>BAC: onBackMotion(touchX, touchY, action, swipeEdge)
    BAC->>BAC: determine back destination
    BAC->>Runner: onBackStarted(BackEvent)
    loop gesture in progress
        User->>BAC: onBackProgressed(BackEvent)
        BAC->>Anim: onBackProgressed(progress, edge)
        Anim->>SF: SurfaceControl.Transaction (scale, translate)
    end
    alt user commits
        User->>BAC: onBackInvoked
        BAC->>Anim: playCloseAnimation
        Anim->>SF: final animation to completion
    else user cancels
        User->>BAC: onBackCancelled
        BAC->>Anim: playCancelAnimation
        Anim->>SF: animate back to original state
    end
```

### 14.8.3 BackAnimationController

`BackAnimationController` is the central coordinator.  It receives motion
events from the system's back gesture detector.  It determines the
navigation target (cross-activity, cross-task, or app callback).  Then it
dispatches to the appropriate animation runner:

```
// frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/back/BackAnimationController.java

public class BackAnimationController ... {
    ...
}
```

### 14.8.4 Animation Types

| Animation Class | When Used |
|---|---|
| `CrossActivityBackAnimation` | Going back within the same task |
| `CrossTaskBackAnimation` | Going back to the previous task |
| `CustomCrossActivityBackAnimation` | Apps providing custom back previews |
| `DefaultCrossActivityBackAnimation` | Default cross-activity animation |

### 14.8.5 Gesture-Driven Animation

Unlike traditional animations that run on a fixed timeline, predictive back
animations are **gesture-driven**: their progress is directly tied to the
user's finger position.  The `BackEvent` provides:

- `progress` -- 0.0 (start) to 1.0 (committed)
- `touchX`, `touchY` -- Current finger position
- `swipeEdge` -- `EDGE_LEFT` or `EDGE_RIGHT`

The animation computes scale, translation, and corner radius as functions
of progress, applying them through `SurfaceControl.Transaction` each frame.

### 14.8.6 BackAnimationController State Machine

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> GestureStarted: onBackMotion DOWN
    GestureStarted --> Progressing: onBackProgressed
    Progressing --> Progressing
    Progressing --> Committed: onBackInvoked
    Progressing --> Cancelled: onBackCancelled
    Committed --> PlayingClose: close anim
    Cancelled --> PlayingCancel: cancel anim
    PlayingClose --> TransitionFinished: animation done
    PlayingCancel --> Idle: animation done
    TransitionFinished --> Idle: cleanup
```

The self-transition on `Progressing` is the continuous stream of
`onBackProgressed` callbacks delivered as the user drags.

### 14.8.7 Progress-to-Transform Mapping

The predictive back animations map gesture progress to visual transforms
using functions defined in pieces.  For the default cross-activity animation:

| Progress | Scale | Translation X | Corner Radius |
|---|---|---|---|
| 0.0 | 1.0 | 0 | 0 |
| 0.3 | ~0.95 | proportional | increasing |
| 0.6 | ~0.9 | proportional | increasing |
| 1.0 | 0.85 | max | max |

The animation curves are designed to:

1. Start with minimal visual change (low sensitivity near edge)
2. Gradually increase the preview effect
3. Provide clear visual feedback about the back destination

### 14.8.8 Back Animation and Shell Transitions Integration

When predictive back commits, it triggers a shell transition.  The
`FLAG_BACK_GESTURE_ANIMATED` flag on the `TransitionInfo` tells the Shell
that this transition was initiated by a back gesture.  The animation
should continue smoothly from the current preview state, not start from
scratch.

### 14.8.9 Back Animation Transform Details

The default cross-activity back animation applies these transforms as
functions of gesture progress and finger position:

```
// Simplified transform calculations, using the real constants from
// CrossActivityBackAnimation.kt:
//   MAX_SCALE = 0.85f, INITIAL_ENTERING_SCALE = 0.95f

// Scale shrinks the departing activity toward MAX_SCALE
float scale = lerp(1.0f, MAX_SCALE /* 0.85f */, progress);
transaction.setScale(leash, scale, scale);

// Translation follows the finger horizontally
float maxTranslation = displayWidth * 0.05f;
float translationX = (swipeEdge == EDGE_LEFT)
    ? maxTranslation * progress
    : -maxTranslation * progress;
transaction.setPosition(leash, translationX, 0);

// Corner radius increases with progress
float cornerRadius = lerp(0, displayCornerRadius, progress);
transaction.setCornerRadius(leash, cornerRadius);

// The entering activity peeks from behind, scaling in sync with
// the closing target from INITIAL_ENTERING_SCALE toward MAX_SCALE
float enterScale = lerp(INITIAL_ENTERING_SCALE /* 0.95f */,
        MAX_SCALE /* 0.85f */, progress);
transaction.setScale(enterLeash, enterScale, enterScale);
```

The visual effect is:

1. The current activity shrinks slightly and slides in the swipe direction
2. Its corners round off to match the display corners
3. The previous activity peeks from behind, scaling in sync with the departing one

### 14.8.10 ProgressVelocityTracker

`ProgressVelocityTracker.kt` tracks the velocity of the back gesture
progress value.  This velocity is used to determine:

- Whether the gesture was a quick fling (should commit immediately)
- The initial velocity for any spring animations during commit/cancel
- Whether to play the commit or cancel animation

On the framework side, `BackProgressAnimator`
(`frameworks/base/core/java/android/window/BackProgressAnimator.java:236-248`)
drives the predictive back progress `SpringAnimation` and enforces monotonic
frame times in `updateProgressValue()`.  It clamps `frameTime` with
`Math.max(frameTime, mLastFrameTime)` so stale Choreographer VSYNC timestamps
never precede synthetic `System.nanoTime()` timestamps from `onBackStarted()`
or `reset()`.

---

## 14.9 Physics-Based Animations

### 14.9.1 Overview

Physics-based animations produce more natural motion by simulating physical
forces (springs, friction) rather than following fixed timing curves.
Unlike `ValueAnimator` which runs for a fixed duration, physics animations
run until the simulated system reaches equilibrium.

Source directory:
`frameworks/base/core/java/com/android/internal/dynamicanimation/animation/`
(6 files)

This is the platform's own internal copy of the physics-animation engine.  The
API that apps compile against is the AndroidX `androidx.dynamicanimation`
library.  It ships as a Jetpack artifact, not as platform source.  In the AOSP
tree it appears only under `prebuilts/`, not as buildable source.
The two share the same design and class names; the platform copy here is what
the framework's own UI uses internally.

### 14.9.2 DynamicAnimation Base Class

`DynamicAnimation` is the abstract base for all physics animations.  It
registers with `AnimationHandler` (same as `ValueAnimator`) for frame
callbacks:

```
// frameworks/base/core/java/com/android/internal/dynamicanimation/animation/DynamicAnimation.java, lines 44-45

@RavenwoodKeepWholeClass
public abstract class DynamicAnimation<T extends DynamicAnimation<T>>
        implements AnimationHandler.AnimationFrameCallback {
```

It provides pre-defined `ViewProperty` constants for common View properties:

```
// DynamicAnimation.java, lines 60-71

public static final ViewProperty TRANSLATION_X = new ViewProperty("translationX") {
    @Override
    public void setValue(View view, float value) {
        view.setTranslationX(value);
    }
    @Override
    public Float get(View view) {
        return view.getTranslationX();
    }
};
```

Available ViewProperty constants: `TRANSLATION_X`, `TRANSLATION_Y`,
`TRANSLATION_Z`, `SCALE_X`, `SCALE_Y`, `ROTATION`, `ROTATION_X`,
`ROTATION_Y`, `X`, `Y`, `Z`, `ALPHA`, `SCROLL_X`, `SCROLL_Y`.

In Android 17 QPR2, `DynamicAnimation`, `SpringAnimation`, `FlingAnimation`,
`SpringForce`, and `FloatValueHolder` carry `@RavenwoodKeepWholeClass` for
host-side Ravenwood testing.

### 14.9.3 SpringAnimation

`SpringAnimation` drives motion using a `SpringForce` -- a damped harmonic
oscillator:

```
// frameworks/base/core/java/com/android/internal/dynamicanimation/animation/SpringAnimation.java, lines 59-64

public final class SpringAnimation extends DynamicAnimation<SpringAnimation> {
    private SpringForce mSpring = null;
    private float mPendingPosition = UNSET;
    private static final float UNSET = Float.MAX_VALUE;
    private boolean mEndRequested = false;
    ...
}
```

Usage (from the class Javadoc):

```java
// Create a spring animation targeting view's X property
final SpringAnimation anim = new SpringAnimation(view, DynamicAnimation.X, 0)
        .setStartVelocity(5000);
anim.start();

// With custom spring configuration
SpringForce spring = new SpringForce(0)
        .setDampingRatio(SpringForce.DAMPING_RATIO_LOW_BOUNCY)
        .setStiffness(SpringForce.STIFFNESS_LOW);
final SpringAnimation anim2 = new SpringAnimation(view, DynamicAnimation.SCALE_Y)
        .setMinValue(0).setSpring(spring).setStartValue(1);
anim2.start();
```

### 14.9.4 SpringForce

`SpringForce` models a damped harmonic oscillator with two key parameters:

```
// frameworks/base/core/java/com/android/internal/dynamicanimation/animation/SpringForce.java, lines 36-74

public final class SpringForce implements Force {
    public static final float STIFFNESS_HIGH = 10_000f;
    public static final float STIFFNESS_MEDIUM = 1500f;
    public static final float STIFFNESS_LOW = 200f;
    public static final float STIFFNESS_VERY_LOW = 50f;

    public static final float DAMPING_RATIO_HIGH_BOUNCY = 0.2f;
    public static final float DAMPING_RATIO_MEDIUM_BOUNCY = 0.5f;
    public static final float DAMPING_RATIO_LOW_BOUNCY = 0.75f;
    public static final float DAMPING_RATIO_NO_BOUNCY = 1f;
    ...
}
```

The physics simulation uses the damped harmonic oscillator equation:

```
m * x'' + c * x' + k * x = 0
```

Where:

- `k` = stiffness (spring constant)
- `c` = damping coefficient (derived from damping ratio and natural frequency)
- `m` = mass (normalized to 1)

The `naturalFreq` is `sqrt(stiffness)`, and the solution depends on the
damping ratio:

| Damping Ratio | Behavior | Solution Type |
|---|---|---|
| = 0 | Oscillates forever | Undamped |
| < 1 | Overshoots, oscillates | Under-damped |
| = 1 | Fastest return, no overshoot | Critically damped |
| > 1 | Slow return, no overshoot | Over-damped |

```mermaid
graph LR
    subgraph "Spring Damping Behavior"
        direction TB
        A["Undamped (0.0)"] -.->|"oscillates forever"| X[Position over time]
        B["Under-damped (0.2-0.75)"] -.->|"bouncy"| X
        C["Critically damped (1.0)"] -.->|"fastest settle"| X
        D["Over-damped (>1.0)"] -.->|"slow settle"| X
    end
```

### 14.9.5 FlingAnimation

`FlingAnimation` simulates a fling gesture with friction.  It starts with an
initial velocity and decelerates due to a friction force.  The animation ends
when velocity drops below a threshold.

The friction model uses exponential decay:
```
velocity(t) = initialVelocity * e^(-friction * t)
position(t) = initialPosition + initialVelocity/friction * (1 - e^(-friction * t))
```

### 14.9.6 SpringForce Internal Computation

The SpringForce class pre-computes intermediate values for efficient
per-frame evaluation.  The initialization depends on the damping regime:

**Under-damped** (damping ratio < 1):
```
dampedFreq = naturalFreq * sqrt(1 - dampingRatio^2)
```

The position and velocity at time `t` are computed analytically using
the exact solution to the damped harmonic oscillator differential equation.
For the under-damped case only `dampedFreq` is pre-computed.  The
solution uses the real-valued sin/cos form (no complex gammas appear in
the code).

**Critically damped** (damping ratio = 1):
```
position(t) = (c1 + c2 * t) * e^(-naturalFreq * t)
velocity(t) = (c2 - naturalFreq * (c1 + c2 * t)) * e^(-naturalFreq * t)
```

**Over-damped** (damping ratio > 1):
```
gammaPlus  = -dampingRatio * naturalFreq + naturalFreq * sqrt(dampingRatio^2 - 1)
gammaMinus = -dampingRatio * naturalFreq - naturalFreq * sqrt(dampingRatio^2 - 1)
```

The animation checks for convergence each frame by comparing both position
and velocity against thresholds:

```
valueThreshold    = minVisibleChange * THRESHOLD_MULTIPLIER (0.75)
velocityThreshold = valueThreshold * VELOCITY_THRESHOLD_MULTIPLIER (62.5)
```

`DynamicAnimation.THRESHOLD_MULTIPLIER` is 0.75
(`frameworks/base/core/java/com/android/internal/dynamicanimation/animation/DynamicAnimation.java:295`),
so the value threshold sits a little under the minimum visible change.
The `VELOCITY_THRESHOLD_MULTIPLIER` (1000.0 / 16.0 = 62.5) means this.
If it would take more than one frame (16ms) to move by the value
threshold at the current velocity, the spring is considered at rest.

### 14.9.7 DynamicAnimation Lifecycle

```mermaid
stateDiagram-v2
    [*] --> Created
    Created --> Running: start
    Running --> Running: doAnimationFrame each VSYNC
    Running --> Ended: force reaches equilibrium
    Running --> Cancelled: cancel
    Ended --> [*]
    Cancelled --> [*]

    note right of Running
        Each frame:
        1. Get delta time
        2. Ask Force for new value/velocity
        3. Check min/max bounds
        4. Update property on target
        5. Check if at rest
    end note
```

### 14.9.8 FlingAnimation Detailed Behavior

FlingAnimation uses an exponential decay model with configurable friction:

```
position(t) = startPosition + startVelocity / friction * (1 - e^(-friction * t))
velocity(t) = startVelocity * e^(-friction * t)
```

The friction coefficient determines how quickly the fling decelerates:

| Friction Value | Behavior | Typical Use |
|---|---|---|
| 0.1 | Very slippery, long fling | Ice-like surfaces |
| 0.5 | Low friction | Smooth scrolling lists |
| 1.0 | Default | Standard fling |
| 1.5 | Moderate friction | Slower deceleration |
| 3.0 | High friction | Quick stop |
| 10.0 | Very high friction | Near-instant stop |

The animation stops when the absolute velocity falls below the velocity
threshold.  `FlingAnimation` derives that from the value threshold that
`DynamicAnimation` hands it -- `minVisibleChange * 0.75`
(`THRESHOLD_MULTIPLIER`) -- and multiplies it by the
`VELOCITY_THRESHOLD_MULTIPLIER` of 1000/16 = 62.5
(`frameworks/base/core/java/com/android/internal/dynamicanimation/animation/FlingAnimation.java:173,202`).
The threshold is therefore `minVisibleChange * 46.875` -- roughly 47
pixels/second for position properties with the default 1-pixel minimum
visible change.  This is the velocity at which it would take more than one
16 ms frame to cover the value threshold.

FlingAnimation also supports min/max bounds.  When the value hits a bound,
the animation stops immediately (no bounce).  To add bounce behavior,
chain a `SpringAnimation` when the fling ends at a boundary:

```java
FlingAnimation fling = new FlingAnimation(view, DynamicAnimation.TRANSLATION_X);
fling.setMinValue(0f);
fling.setMaxValue(maxX);
fling.addEndListener((anim, canceled, value, velocity) -> {
    // If ended at a boundary with remaining velocity, spring back
    if (value <= 0 || value >= maxX) {
        float target = Math.max(0, Math.min(value, maxX));
        new SpringAnimation(view, DynamicAnimation.TRANSLATION_X, target)
            .setStartVelocity(velocity)
            .start();
    }
});
```

### 14.9.9 DynamicAnimation ViewProperty Architecture

The `ViewProperty` abstract class provides a type-safe, no-reflection
mechanism for animating View properties:

```mermaid
classDiagram
    class FloatProperty~View~ {
        <<abstract>>
        +setValue(View, float)*
        +get(View) Float*
    }
    class ViewProperty {
        <<abstract>>
    }
    class TRANSLATION_X
    class TRANSLATION_Y
    class TRANSLATION_Z
    class SCALE_X
    class SCALE_Y
    class ROTATION
    class ROTATION_X
    class ROTATION_Y
    class ALPHA
    class X
    class Y
    class Z
    class SCROLL_X
    class SCROLL_Y

    FloatProperty <|-- ViewProperty
    ViewProperty <|-- TRANSLATION_X
    ViewProperty <|-- TRANSLATION_Y
    ViewProperty <|-- TRANSLATION_Z
    ViewProperty <|-- SCALE_X
    ViewProperty <|-- SCALE_Y
    ViewProperty <|-- ROTATION
    ViewProperty <|-- ROTATION_X
    ViewProperty <|-- ROTATION_Y
    ViewProperty <|-- ALPHA
    ViewProperty <|-- X
    ViewProperty <|-- Y
    ViewProperty <|-- Z
    ViewProperty <|-- SCROLL_X
    ViewProperty <|-- SCROLL_Y
```

Each property directly calls the corresponding View setter method, avoiding
reflection overhead:

```java
public static final ViewProperty ALPHA = new ViewProperty("alpha") {
    @Override
    public void setValue(View view, float value) {
        view.setAlpha(value);
    }
    @Override
    public Float get(View view) {
        return view.getAlpha();
    }
};
```

### 14.9.10 Force Interface

The `Force` interface abstracts the physics model, enabling custom force
implementations:

```java
interface Force {
    /**
     * Returns the acceleration at the given position and velocity.
     * @param position current position
     * @param velocity current velocity
     * @return acceleration
     */
    float getAcceleration(float position, float velocity);

    /**
     * Returns whether the animation is at equilibrium.
     * @param value current value
     * @param velocity current velocity
     * @return true if at rest
     */
    boolean isAtEquilibrium(float value, float velocity);
}
```

Note that `Force` is deliberately package-private -- its source comment
reads "Hide this for now, in case we want to change the API"
(`frameworks/base/core/java/com/android/internal/dynamicanimation/animation/Force.java`).
It is therefore not an app-facing extension point: only the in-tree
`SpringForce` and `FlingAnimation.DragForce` implement it.

### 14.9.11 Scroller and OverScroller Physics

While not part of the `DynamicAnimation` package, `Scroller` and
`OverScroller` implement the fling physics used by all standard scrollable
views.

`OverScroller` is a separate class (not a subclass of `Scroller`) that
offers a Scroller-like API plus elastic overscroll behavior at
edges.  The overscroll effect uses a spring-like model where the
displacement is proportional to the scroll velocity at the edge:

```mermaid
graph LR
    subgraph "OverScroller States"
        SCROLL[Scrolling] -->|reach edge with velocity| OVER[Overscroll]
        OVER -->|spring back| SCROLL
        SCROLL -->|fling| FLING[Flinging]
        FLING -->|reach edge| OVER
        FLING -->|decelerate to stop| SCROLL
    end
```

The fling deceleration model uses a spline-based interpolation that
approximates physical friction more accurately than pure exponential
decay.

### 14.9.12 Physics Animation Integration with Shell and SystemUI

The Shell process uses physics animations extensively for interactive
animations.  Bubble animations, for example, use spring dynamics to make
bubbles feel physically connected to the user's finger.  In SystemUI's
`TransitionAnimator`
(`frameworks/base/packages/SystemUI/animation/src/com/android/systemui/animation/TransitionAnimator.kt:144, 986-1020`),
`SharedContainerTransitionAnimator` (`SharedContainerTransitionAnimator.kt:409`)
enables wobbly spring landing when `com.android.systemui.animation_library_spring_wobble`
is enabled (read-only enabled in `cp4a`).  The trailing edge sticks when the
spring overshoots its target pivot edge.

### 14.9.13 Scroller and OverScroller

While not part of the `DynamicAnimation` package, `Scroller` and
`OverScroller` in `android.widget` provide physics-based scrolling models:

- `Scroller` -- Basic fling with deceleration
- `OverScroller` -- Adds elastic overscroll at boundaries

These are used by `ScrollView`, `ListView`, `RecyclerView`, and other
scrollable containers for their fling behavior.

---

## 14.10 Native HWUI Animation

### 14.10.1 Overview

HWUI (Hardware UI) provides native C++ animation support that runs on the
**RenderThread**, completely independent of the UI thread.  This means
animations continue smoothly even if the UI thread is blocked (e.g., during
garbage collection or heavy layout).

Source files in `frameworks/base/libs/hwui/`:

| File | Purpose |
|---|---|
| `Animator.cpp` | Base animation engine |
| `Animator.h` | Animation class declarations |
| `AnimatorManager.cpp` | Per-RenderNode animation management |
| `AnimatorManager.h` | Manager declarations |
| `Interpolator.cpp` | Native interpolator implementations |
| `AnimationContext.cpp` | Frame timing context |
| `PropertyValuesAnimatorSet.cpp` | Multi-property animation set |

### 14.10.2 BaseRenderNodeAnimator

The core native animation class manages a state machine that synchronizes
between UI thread (staging) and RenderThread (actual animation):

```
// frameworks/base/libs/hwui/Animator.cpp, lines 34-47

BaseRenderNodeAnimator::BaseRenderNodeAnimator(float finalValue)
        : mTarget(nullptr)
        , mStagingTarget(nullptr)
        , mFinalValue(finalValue)
        , mDeltaValue(0)
        , mFromValue(0)
        , mStagingPlayState(PlayState::NotStarted)
        , mPlayState(PlayState::NotStarted)
        , mHasStartValue(false)
        , mStartTime(0)
        , mDuration(300)
        , mStartDelay(0)
        , mMayRunAsync(true)
        , mPlayTime(0) {}
```

### 14.10.3 Staging Pattern

HWUI animations use a **staging pattern** to safely transfer animation state
from the UI thread to the RenderThread:

```mermaid
sequenceDiagram
    participant UI as UI Thread
    participant RT as RenderThread

    UI->>UI: animator.start()
    Note over UI: mStagingPlayState = Running
    Note over UI: mStagingRequests.push(Start)
    UI->>RT: syncFrameState (next frame)
    RT->>RT: pushStaging()
    Note over RT: resolve staging requests
    Note over RT: mPlayState = Running
    loop each RenderThread frame
        RT->>RT: animate(context)
        Note over RT: compute fraction from time
        Note over RT: apply interpolator
        Note over RT: update RenderNode property
    end
```

### 14.10.4 PlayState Machine

```
// Animator.cpp, lines 118-151 (resolveStagingRequest)

switch (request) {
    case Request::Start:
        mPlayState = PlayState::Running;
        break;
    case Request::Reverse:
        mPlayState = PlayState::Reversing;
        break;
    case Request::Reset:
        mPlayTime = 0;
        mPlayState = PlayState::Finished;
        mPendingActionUponFinish = Action::Reset;
        break;
    case Request::Cancel:
        mPlayState = PlayState::Finished;
        break;
    case Request::End:
        mPlayTime = mPlayState == PlayState::Reversing ? 0 : mDuration;
        mPlayState = PlayState::Finished;
        mPendingActionUponFinish = Action::End;
        break;
}
```

```mermaid
stateDiagram-v2
    [*] --> NotStarted
    NotStarted --> Running: Start request
    NotStarted --> Reversing: Reverse request
    Running --> Finished: duration elapsed / Cancel / End
    Running --> Reversing: Reverse request
    Reversing --> Finished: play time reaches 0 / Cancel / End
    Reversing --> Running: Start request
    Finished --> [*]
    Finished --> Running: Reset + Start
```

### 14.10.5 AnimatorManager

`AnimatorManager` manages all animations attached to a single
`RenderNode`:

```
// frameworks/base/libs/hwui/AnimatorManager.cpp, lines 34-55

AnimatorManager::AnimatorManager(RenderNode& parent)
        : mParent(parent), mAnimationHandle(nullptr), mCancelAllAnimators(false) {}

void AnimatorManager::addAnimator(const sp<BaseRenderNodeAnimator>& animator) {
    RenderNode* stagingTarget = animator->stagingTarget();
    if (stagingTarget == &mParent) return;
    mNewAnimators.emplace_back(animator.get());
    if (stagingTarget) {
        stagingTarget->removeAnimator(animator);
    }
    animator->attach(&mParent);
}
```

The `pushStaging()` method transfers new animators from the staging list
to the active list, and `animate()` advances all active animators for the
current frame.

### 14.10.6 Java-Side JNI Bridge

On the Java side, `RenderNodeAnimator` wraps native
HWUI animators.  Its clients are platform components that animate
`RenderNode` properties directly -- `RippleDrawable` (via `RippleForeground`
and `RippleAnimationSession`) and the circular-reveal `RevealAnimator`.
`view.animate()` is not a client.  It runs a plain UI-thread
`ValueAnimator` that calls View setters each frame.

(`AnimatedVectorDrawable`
also animates on the RenderThread, but by a different route.  Its
`VectorDrawableAnimatorRT` builds a native `PropertyValuesAnimatorSet` via
`nCreateAnimatorSet()`.  It registers the set on the target `RenderNode` with
`registerVectorDrawableAnimator()`, and so bypasses `RenderNodeAnimator`
entirely.)

```java
// When a ripple (or reveal) animation starts:
// 1. The client creates a RenderNodeAnimator for a RenderNode property
// 2. RenderNodeAnimator calls nStart() via JNI
// 3. Native BaseRenderNodeAnimator starts on RenderThread
// 4. Each RenderThread frame: native animate() updates RenderNode
// 5. No UI thread involvement after start!
```

### 14.10.7 HWUI animate() Core Loop

The `animate()` method on BaseRenderNodeAnimator computes the current
value each RenderThread frame:

#### HWUI animate() Evaluation Flow

```mermaid
flowchart TD
    A[RenderThread frame] --> B[AnimatorManager.animate]
    B --> C{For each active animator}
    C --> D[Compute playTime from currentFrameTime - startTime]
    D --> E{playTime >= startDelay?}
    E -->|No| F[Still in delay, skip]
    E -->|Yes| G[fraction = playTime / duration]
    G --> H[Clamp fraction to 0..1]
    H --> I[interpolatedFraction = interpolator.interpolate fraction]
    I --> J[value = fromValue + deltaValue * interpolatedFraction]
    J --> K[Update RenderNode property]
    K --> L{fraction >= 1.0?}
    L -->|Yes| M[Mark finished, schedule callback to UI thread]
    L -->|No| N[Continue next frame]
```

### 14.10.8 Property Types in HWUI

HWUI can animate these RenderNode properties natively:

| Property | Type | Description |
|---|---|---|
| `TRANSLATION_X` | float | Horizontal translation |
| `TRANSLATION_Y` | float | Vertical translation |
| `TRANSLATION_Z` | float | Z-axis translation (elevation) |
| `SCALE_X` | float | Horizontal scale |
| `SCALE_Y` | float | Vertical scale |
| `ROTATION` | float | Z-axis rotation |
| `ROTATION_X` | float | X-axis rotation (3D) |
| `ROTATION_Y` | float | Y-axis rotation (3D) |
| `ALPHA` | float | Opacity |
| `X` | float | Absolute X position |
| `Y` | float | Absolute Y position |
| `Z` | float | Absolute Z position |

These map directly to RenderNode properties and are applied during the
display list replay phase without any Java callback.

### 14.10.9 HWUI Interpolator Implementation

The native interpolator infrastructure mirrors Java exactly.  In
`frameworks/base/libs/hwui/Interpolator.cpp`:

| Native Interpolator | Java Equivalent | Formula |
|---|---|---|
| `AccelerateDecelerateInterpolator` | Same | `cos((t+1)*PI)/2 + 0.5` |
| `AccelerateInterpolator` | Same | `t^(2*factor)` |
| `DecelerateInterpolator` | Same | `1-(1-t)^(2*factor)` |
| `LinearInterpolator` | Same | `t` |
| `PathInterpolator` | Same | Binary search on path points |
| `OvershootInterpolator` | Same | Cubic overshoot |
| `AnticipateInterpolator` | Same | Anticipation curve |
| `BounceInterpolator` | Same | Piecewise bounce |
| `CycleInterpolator` | Same | `sin(2*PI*cycles*t)` |
| `LUTInterpolator` | N/A | Lookup table from Java samples |

The `LUTInterpolator` is a special native interpolator used when a Java
interpolator does not have a native equivalent.  `FallbackLUTInterpolator.createLUT()`
samples the Java interpolator on the UI thread when the interpolator is
applied to a `RenderNodeAnimator` (up to 300 samples, one per frame
interval).  Only the resulting native lookup-table pointer goes to the
RenderThread.

### 14.10.10 PropertyValuesAnimatorSet (Native)

For `AnimatedVectorDrawable`, the native `PropertyValuesAnimatorSet`
(`frameworks/base/libs/hwui/PropertyValuesAnimatorSet.cpp`) provides a
complete AnimatorSet implementation in C++ that runs on the RenderThread.
This enables complex multi-property AVD animations to run without any
Java callbacks.  In Android 17 QPR2, `PropertyValuesAnimatorSet::onFinished()`
(`PropertyValuesAnimatorSet.cpp:46-59`) moves `mOneShotListener` into a local
`sp<AnimationListener>` and clears the member before invoking
`onAnimationFinished()`, avoiding a race with `mStagingOneShotListener`
(`PropertyValuesAnimatorSet.h:78-80`).

### 14.10.11 AnimationContext and Frame Timing

`AnimationContext` provides the frame timing context for native animations:

```cpp
// AnimationContext provides frameTimeMs() used by animations
// to calculate elapsed time and fraction
class AnimationContext {
    nsecs_t frameTimeMs();
    virtual void startFrame(TreeInfo::TraversalMode mode);
    void runRemainingAnimations(TreeInfo& info);
    // ...
};
```

The frame time is the same VSYNC timestamp the UI thread's Choreographer
recorded for the frame.  `DrawFrameTask::syncFrameState()` reads it from
the frame info and pushes it into the RenderThread's `TimeLord`.
`AnimationContext::startFrame()` reads it back via `latestVsync()`.  Only
for RenderThread-driven frames does the RenderThread feed `TimeLord` its own
VSYNC timestamp.  These are frames where the UI thread is not producing
frames, as with a running `RenderNodeAnimator` after the UI thread goes
idle.

### 14.10.12 HWUI Animation and Display Lists

HWUI animations modify `RenderNode` properties, which are applied during
display list replay.  The modification happens **in-place** without
re-recording the display list, making property animations extremely
efficient:

```mermaid
graph TD
    subgraph "UI Thread"
        DL[Record Display List] --> |"only on layout/draw"| SYNC[Sync to RenderThread]
    end

    subgraph "RenderThread"
        SYNC --> PS[pushStaging - transfer new animators]
        PS --> AN[animate - update RenderNode properties]
        AN --> DRAW[Draw display list with updated properties]
        DRAW --> |"properties applied during replay"| GPU[GPU render]
    end

    style AN fill:#f96,stroke:#333,stroke-width:2px
```

Because animations modify properties but not the display list structure,
the RenderThread can animate smoothly even if the UI thread never runs.
This is why a `RippleDrawable` ripple or an `AnimatedVectorDrawable`
(API 25+) continues smoothly during GC pauses.  A UI-thread animator would
stutter.  This includes `view.animate()`, which is backed by a plain
`ValueAnimator`.

### 14.10.13 HWUI vs Java Animation Performance

| Aspect | Java (ValueAnimator / ObjectAnimator) | Native (HWUI) |
|---|---|---|
| Thread | UI Thread | RenderThread |
| Survives UI jank | No | Yes |
| Property types | Any Java property | RenderNode properties only |
| Flexibility | High (custom evaluators) | Limited (float properties) |
| Overhead | Boxing of animated values; reflection only for name-based `ObjectAnimator` property lookup | Direct native property set |
| Use case | Complex, multi-object | Simple view property animations |

---

## 14.11 Drawable and Vector Animations

### 14.11.1 AnimatedVectorDrawable

`AnimatedVectorDrawable` animates the
individual properties of a `VectorDrawable` -- paths, groups, and fills.
Starting from API 25, it runs on the **RenderThread** for jank-free
performance:

```
// frameworks/base/graphics/java/android/graphics/drawable/AnimatedVectorDrawable.java, lines 77-85

/**
 * Starting from API 25, AnimatedVectorDrawable runs on RenderThread (as
 * opposed to on UI thread for earlier APIs). This means animations in
 * AnimatedVectorDrawable can remain smooth even when there is heavy workload
 * on the UI thread.
 */
```

### 14.11.2 AVD Architecture

```mermaid
graph TD
    subgraph "XML Resources"
        AVD["animated-vector XML"] --> VD["VectorDrawable XML"]
        AVD --> OA1["ObjectAnimator XML (path)"]
        AVD --> OA2["ObjectAnimator XML (group)"]
    end

    subgraph "Runtime"
        AVD2[AnimatedVectorDrawable] --> VDS[VectorDrawableState]
        AVD2 --> AS[AnimatorSet]
        AS --> OA3[ObjectAnimator - pathData]
        AS --> OA4[ObjectAnimator - fillColor]
        AS --> OA5[ObjectAnimator - rotation]
    end

    subgraph "Rendering"
        AVD2 --> |API 25+| RT[RenderThread native animator]
        AVD2 --> |API < 25| UI[UI Thread animator]
        RT --> Canvas[RecordingCanvas]
        UI --> Canvas
    end
```

### 14.11.3 VectorDrawable Properties

`VectorDrawable` exposes numerous animatable
properties:

| Property | Target | Description |
|---|---|---|
| `pathData` | Path | SVG path morphing |
| `fillColor` | Path | Fill color |
| `fillAlpha` | Path | Fill opacity |
| `strokeColor` | Path | Stroke color |
| `strokeAlpha` | Path | Stroke opacity |
| `strokeWidth` | Path | Stroke width |
| `trimPathStart` | Path | Trim start (0-1) |
| `trimPathEnd` | Path | Trim end (0-1) |
| `trimPathOffset` | Path | Trim offset |
| `rotation` | Group | Group rotation |
| `pivotX`, `pivotY` | Group | Rotation pivot |
| `scaleX`, `scaleY` | Group | Group scale |
| `translateX`, `translateY` | Group | Group translation |

### 14.11.4 AVD RenderThread Execution Path

Starting from API 25, AVD animations execute natively on the RenderThread
through this path:

```mermaid
sequenceDiagram
    participant App as Application Code
    participant AVD as AnimatedVectorDrawable
    participant AVDS as AnimatorSet (native)
    participant RT as RenderThread
    participant RN as RenderNode
    participant VD as VectorDrawable (native)

    App->>AVD: avd.start()
    AVD->>AVDS: Start native AnimatorSet
    AVDS->>RT: Register with RenderThread frame callback
    loop each RenderThread frame
        RT->>AVDS: onAnimationFrame(frameTime)
        AVDS->>AVDS: Compute interpolated values
        AVDS->>VD: Update path data / colors / transforms
        VD->>RN: Invalidate RenderNode
        RN->>RT: Redraw vector tree to cache texture
        RT->>RT: Draw frame
    end
    AVDS->>AVD: Animation complete callback
    AVD->>App: AnimationCallback.onAnimationEnd()
```

The key advantage is that the entire animation loop happens on the
RenderThread without any Java/JNI overhead per frame.  The loop covers
value computation, property update, and drawing.

### 14.11.5 Path Morphing in AVD

One of the most powerful AVD features is **path morphing** -- smoothly
transitioning between two SVG path shapes.  This requires:

1. Both paths must have the same number and types of path commands
2. The framework interpolates each control point independently
3. The result is a smooth morph between shapes

```xml
<objectAnimator
    android:propertyName="pathData"
    android:valueFrom="M0,0 L24,0 L24,24 L0,24 Z"
    android:valueTo="M12,0 L24,12 L12,24 L0,12 Z"
    android:valueType="pathType"
    android:duration="500"/>
```

This morphs a square into a diamond.  The framework uses `PathParser` to
decompose each path into a sequence of points, then linearly interpolates
each point between the start and end positions.

### 14.11.6 Trim Path Animation

The trim path properties (`trimPathStart`, `trimPathEnd`, `trimPathOffset`)
enable "drawing" effects where a path appears to be drawn progressively:

```xml
<!-- Animate trimPathEnd from 0 to 1 to "draw" the path -->
<objectAnimator
    android:propertyName="trimPathEnd"
    android:valueFrom="0"
    android:valueTo="1"
    android:duration="1000"/>
```

Combined with `trimPathOffset`, this can create circular loading spinners
and progress indicators.

### 14.11.7 AVD Performance Characteristics

| Aspect | API < 25 | API >= 25 |
|---|---|---|
| Thread | UI Thread | RenderThread |
| Path morphing | Per-frame JNI | Pure native |
| Multiple AVDs | Each adds UI load | Independent of UI |
| During GC | Stutters | Smooth |
| During layout | Stutters | Smooth |

AOSP imposes no path-node cap on either path; the RenderThread route only
changes which thread evaluates the animators.  Heavier path data still
costs more per frame either way, so complexity remains a budgeting concern
rather than a hard limit.

Best practices for AVD performance:

1. Keep path complexity low (fewer path commands = less computation)
2. Prefer transforms (rotation, scale, translation) over path morphing
3. Use trim path for "drawing" effects instead of path morphing
4. Pre-compose complex shapes in a vector editor rather than animating
   many simple shapes

### 14.11.8 VectorDrawable Rendering Pipeline

```mermaid
flowchart TD
    A[XML/Code defines VectorDrawable] --> B[Parse groups, paths, clips]
    B --> C[Build native VectorDrawable tree]
    C --> D{Animation running?}
    D -->|No| E[Static render to Canvas]
    D -->|Yes| F[AnimatedVectorDrawableState]
    F --> G[Native PropertyValuesAnimatorSet]
    G --> |each frame| H[Update native properties]
    H --> I[Invalidate RenderNode]
    I --> J[RenderThread redraws VD to texture]
    J --> K[Composite with rest of UI]
```

### 14.11.9 AnimationDrawable

`AnimationDrawable` provides simple frame-by-frame animation, displaying
a sequence of drawables at fixed intervals.  Each frame is specified as a
drawable with a duration in the XML:

```xml
<animation-list android:oneshot="false">
    <item android:drawable="@drawable/frame1" android:duration="100"/>
    <item android:drawable="@drawable/frame2" android:duration="100"/>
    <item android:drawable="@drawable/frame3" android:duration="100"/>
</animation-list>
```

### 14.11.10 AnimatedImageDrawable

`AnimatedImageDrawable` (API 28+) supports animated image formats like
GIF and WebP.  It decodes frames on a dedicated worker thread
(`frameworks/base/libs/hwui/hwui/AnimatedImageThread.cpp`).  It schedules
the next frame via `scheduleSelf()` on its `Drawable.Callback` host rather
than through Choreographer.  When it is drawn hardware-accelerated, the
RenderThread drives the animation directly.  Either way, playback stays
smooth without blocking the UI thread.

---

## 14.12 Choreographer

### 14.12.1 Overview

`Choreographer` is the central timing coordinator for all
UI-thread work in Android.  It receives VSYNC signals from the display
subsystem and dispatches ordered callbacks that collectively produce each
frame.

Source:
`frameworks/base/core/java/android/view/Choreographer.java`

### 14.12.2 Callback Types and Ordering

```
// Choreographer.java, lines 336-377

CALLBACK_INPUT           = 0  // Input event processing
CALLBACK_ANIMATION       = 1  // Animation frame callbacks
CALLBACK_INSETS_ANIMATION = 2 // WindowInsetsAnimation updates
CALLBACK_TRAVERSAL       = 3  // View measure/layout/draw
CALLBACK_COMMIT          = 4  // Post-draw commit
```

```mermaid
graph LR
    V[VSYNC Signal] --> I[INPUT]
    I --> A[ANIMATION]
    A --> IA[INSETS_ANIMATION]
    IA --> T[TRAVERSAL]
    T --> C[COMMIT]
    C --> |next VSYNC| V
```

The ordering ensures:

1. Input events are processed first (finger positions updated)
2. Animations run next (properties updated based on new time)
3. Inset animations gather combined inset updates
4. Traversal performs layout and draw with the new state
5. Commit runs post-draw operations after traversal completes

### 14.12.3 Per-Thread Singleton

Each `Looper` thread gets its own Choreographer via `ThreadLocal`:

```
// Choreographer.java, lines 134-148

private static final ThreadLocal<Choreographer> sThreadInstance =
        new ThreadLocal<Choreographer>() {
    @Override
    protected Choreographer initialValue() {
        Looper looper = Looper.myLooper();
        if (looper == null) {
            throw new IllegalStateException("The current thread must have a looper!");
        }
        Choreographer choreographer = new Choreographer(looper);
        if (looper == Looper.getMainLooper()) {
            sMainInstance = choreographer;
        }
        return choreographer;
    }
};
```

In Android 17 the constructor no longer takes a `vsyncSource` argument (see
§14.12.4 and §14.12.11).  A separate `sSfThreadInstance` ThreadLocal supplies
the SurfaceFlinger-timed instance.

### 14.12.4 VSYNC Integration

Choreographer receives VSYNC through `FrameDisplayEventReceiver`.  In Android 17
the `[DisplayEventReceiver][Choreographer] Remove vsyncSource and merge
instances` change dropped the `vsyncSource` parameter from both the
Choreographer constructor and `FrameDisplayEventReceiver`.  A Choreographer is
now distinguished only by an optional `layerHandle` (the default UI instance
passes none; a SurfaceControl-attached instance passes its layer handle):

```
// Choreographer.java, lines 385-406

private Choreographer(Looper looper, long layerHandle) {
    mLooper = looper;
    mHandler = new FrameHandler(looper);
    mDisplayEventReceiver = USE_VSYNC
            ? new FrameDisplayEventReceiver(looper, layerHandle)
            : null;
    mLastFrameTimeNanos = Long.MIN_VALUE;
    mFrameIntervalNanos = (long)(1000000000 / getRefreshRate());
    mCallbackQueues = new CallbackQueue[CALLBACK_LAST + 1];
    for (int i = 0; i <= CALLBACK_LAST; i++) {
        mCallbackQueues[i] = new CallbackQueue();
    }
    ...
}
```

### 14.12.5 Frame Callback Scheduling

```mermaid
sequenceDiagram
    participant App
    participant Choreo as Choreographer
    participant DEV as DisplayEventReceiver
    participant HW as Display Hardware

    App->>Choreo: postFrameCallback(callback)
    Choreo->>Choreo: addCallbackLocked(ANIMATION, callback)
    Choreo->>DEV: scheduleVsync()
    HW->>DEV: VSYNC signal
    DEV->>Choreo: onVsync(timestampNanos, frameIntervalNanos)
    Choreo->>Choreo: doFrame(frameTimeNanos)
    loop for each callback type (0..4)
        Choreo->>Choreo: doCallbacks(callbackType, frameTimeNanos)
    end
```

### 14.12.6 Callback Queue

Each callback type has its own `CallbackQueue` (a singly-linked list sorted
by due time):

```
// Choreographer.java, postCallbackDelayedInternal (lines 644-666)

private void postCallbackDelayedInternal(int callbackType,
        Object action, Object token, long delayMillis) {
    synchronized (mLock) {
        final long now = SystemClock.uptimeMillis();
        final long dueTime = now + delayMillis;
        mCallbackQueues[callbackType].addCallbackLocked(dueTime, action, token);
        if (dueTime <= now) {
            scheduleFrameLocked(now);
        } else {
            Message msg = mHandler.obtainMessage(MSG_DO_SCHEDULE_CALLBACK, action);
            msg.arg1 = callbackType;
            msg.setAsynchronous(true);
            mHandler.sendMessageAtTime(msg, dueTime);
        }
    }
}
```

### 14.12.7 Frame Time and Jank Detection

Choreographer detects skipped frames and logs warnings:

```
// Choreographer.java, lines 185-186
private static final int SKIPPED_FRAME_WARNING_LIMIT = SystemProperties.getInt(
        "debug.choreographer.skipwarning", 30);
```

The famous log message "Skipped N frames! The application may be doing
too much work on its main thread" originates from the `doFrame()` method
when the time gap between frames exceeds `SKIPPED_FRAME_WARNING_LIMIT *
frameInterval`.

### 14.12.8 Buffer Stuffing Recovery

Modern Choreographer includes buffer stuffing detection and recovery
(`BufferStuffingState`, lines 248-295).  When the app is blocked waiting
for buffer release (indicating too many queued frames), Choreographer adds
timing offsets to recover:

```
// Choreographer.java, lines 303-310
public void onWaitForBufferRelease(long durationNanos) {
    if (!USE_BUFFER_STUFFING_RECOVERY) {
        return;
    }
    if (durationNanos > mLastFrameIntervalNanos / 2) {
        mBufferStuffingState.isStuffed.set(true);
    }
}
```

### 14.12.9 FrameInfo for Jank Tracking

```
// Choreographer.java, line 322
FrameInfo mFrameInfo = new FrameInfo();
```

`FrameInfo` records timestamps at key points during frame processing.
The jank tracking infrastructure (Perfetto, HWUI) uses them to measure
where time is spent in each frame.

### 14.12.10 The doFrame() Method

The core frame dispatch method processes all callback types in order:

```mermaid
sequenceDiagram
    participant DEV as DisplayEventReceiver
    participant FH as FrameHandler
    participant Choreo as Choreographer

    DEV->>FH: post self as async Runnable msg
    FH->>Choreo: doFrame(frameTimeNanos)
    Note over DEV,FH: MSG_DO_FRAME is only used on the<br/>USE_VSYNC=false fallback path
    Note over Choreo: Check for skipped frames
    Note over Choreo: Log warning if > 30 frames skipped
    Choreo->>Choreo: mFrameInfo.markInputHandlingStart()
    Choreo->>Choreo: doCallbacks(CALLBACK_INPUT)
    Choreo->>Choreo: mFrameInfo.markAnimationsStart()
    Choreo->>Choreo: doCallbacks(CALLBACK_ANIMATION)
    Choreo->>Choreo: doCallbacks(CALLBACK_INSETS_ANIMATION)
    Choreo->>Choreo: mFrameInfo.markPerformTraversalsStart()
    Choreo->>Choreo: doCallbacks(CALLBACK_TRAVERSAL)
    Choreo->>Choreo: doCallbacks(CALLBACK_COMMIT)
```

Each `doCallbacks()` call extracts all callbacks from the queue whose due
time has passed and invokes them.

### 14.12.11 App vs SurfaceFlinger Timing

Through Android 16, Choreographer carried an explicit VSYNC source on each
instance (`VSYNC_SOURCE_APP` for UI rendering and `VSYNC_SOURCE_SURFACE_FLINGER`
for compositor-timed work).  Android 17 **removed those constants** and merged
the construction path: there is no `vsyncSource` argument anymore.  The
distinction now lives in *which* instance you fetch rather than in a per-VSYNC
enum:

| Instance | Accessor | Usage |
|---|---|---|
| App Choreographer | `Choreographer.getInstance()` | UI rendering (default) |
| SF Choreographer | `Choreographer.getSfInstance()` (now `@Deprecated`) | Compositor-timed operations |
| SurfaceControl-attached | `getInstanceForSurfaceControl(layerHandle, looper)` | Per-layer timing |

App-timed VSYNC still fires slightly earlier than SurfaceFlinger-timed VSYNC to
give the app time to render before composition.  `getSfInstance()` is now
deprecated in favor of using vsync IDs with the regular Choreographer
(`Choreographer.java:434-442`).  For example, `SurfaceAnimationRunner` uses
`Choreographer.getInstance()` on `SurfaceAnimationThread` and applies
transactions with the preferred timeline's vsync ID via `postVsyncCallback()`
(`SurfaceAnimationRunner.java:96, 224-238`).

### 14.12.12 Frame Scheduling

When a callback is posted, Choreographer schedules the next VSYNC if one
is not already scheduled:

```
// Choreographer.java, scheduleFrameLocked (simplified)

private void scheduleFrameLocked(long now) {
    if (!mFrameScheduled) {
        mFrameScheduled = true;
        if (USE_VSYNC) {
            if (isRunningOnLooperThreadLocked()) {
                scheduleVsyncLocked();
            } else {
                // Post message to schedule VSYNC on the correct thread
                Message msg = mHandler.obtainMessage(MSG_DO_SCHEDULE_VSYNC);
                msg.setAsynchronous(true);
                mHandler.sendMessageAtFrontOfQueue(msg);
            }
        } else {
            // Fallback: use delayed message
            final long nextFrameTime = Math.max(
                    mLastFrameTimeNanos / TimeUtils.NANOS_PER_MS + sFrameDelay, now);
            Message msg = mHandler.obtainMessage(MSG_DO_FRAME);
            msg.setAsynchronous(true);
            mHandler.sendMessageAtTime(msg, nextFrameTime);
        }
    }
}
```

Key detail: messages are set as **asynchronous** to bypass any
synchronization barriers on the message queue, ensuring VSYNC processing
is never delayed by other messages.

### 14.12.13 FrameDisplayEventReceiver

The `FrameDisplayEventReceiver` is a private inner class that bridges
between the native display event system and the Java Choreographer:

```java
// Choreographer.java, lines 1831-1894 (simplified). In Android 17 the
// constructor takes (Looper, long layerHandle) -- the vsyncSource argument
// was removed -- and mLastVsyncEventData is a final field copied into rather
// than reassigned.
private final class FrameDisplayEventReceiver extends DisplayEventReceiver
        implements Runnable {
    private final VsyncEventData mLastVsyncEventData = new VsyncEventData();

    @Override
    public void onVsync(long timestampNanos, long physicalDisplayId,
            int frame, VsyncEventData vsyncEventData) {
        ...
        mTimestampNanos = timestampNanos;
        mFrame = frame;
        mLastVsyncEventData.copyFrom(vsyncEventData);
        Message msg = Message.obtain(mHandler, this);
        msg.setAsynchronous(true);
        mHandler.sendMessageAtTime(msg, timestampNanos / TimeUtils.NANOS_PER_MS);
    }

    @Override
    public void run() {
        doFrame(mTimestampNanos, mFrame, mLastVsyncEventData);
    }
}
```

The receiver is a `Runnable` that posts itself as a message.  The message
timestamp matches the VSYNC timestamp, ensuring the frame processing
happens at the correct time relative to other messages in the queue.

### 14.12.14 FPS Divisor

For low-FPS experiments, Choreographer supports an FPS divisor:

```java
void setFPSDivisor(int divisor) {
    if (divisor <= 0) divisor = 1;
    mFPSDivisor = divisor;
}
```

When `mFPSDivisor > 1`, Choreographer skips frames by not processing
every VSYNC.  For example, `mFPSDivisor = 2` on a 120Hz display would
result in 60fps rendering.

### 14.12.15 Choreographer System Properties

| Property | Default | Purpose |
|---|---|---|
| `debug.choreographer.vsync` | true | Enable VSYNC-based timing |
| `debug.choreographer.frametime` | true | Use frame time instead of current time |
| `debug.choreographer.skipwarning` | 30 | Number of skipped frames before warning |

### 14.12.16 VsyncCallback vs FrameCallback

Choreographer offers two callback interfaces:

```java
// Traditional callback - receives only frame time
public interface FrameCallback {
    void doFrame(long frameTimeNanos);
}

// Enhanced callback - receives full VSYNC event data
public interface VsyncCallback {
    void onVsync(FrameData data);
}
```

`VsyncCallback` (API 33+) provides richer information including the
VSYNC ID, preferred frame timeline, and expected presentation time.
This enables more precise animation timing for variable refresh rate
displays.

### 14.12.17 Expected Presentation Time

On devices with variable refresh rate displays, the presentation time may
not be a fixed interval from the VSYNC.  Choreographer exposes the expected
presentation time through `FrameData`, which carries the render start time
and the set of candidate frame timelines.  The per-timeline values (VSYNC id,
deadline, expected present time) live on the nested `FrameTimeline` class, and
`getPreferredFrameTimeline()` returns the platform-preferred one:

```java
public static class FrameData {
    public long getFrameTimeNanos();          // when the frame started rendering
    public FrameTimeline[] getFrameTimelines();
    public FrameTimeline getPreferredFrameTimeline();
    ...
}

public static class FrameTimeline {
    public long getVsyncId();
    public long getExpectedPresentationTimeNanos();
    public long getDeadlineNanos();
}
```

Animations can read the preferred timeline's expected presentation time.
With it they pre-compute the value that will be visible when the frame
actually appears on screen.  This is not the value at the animation callback
time.

### 14.12.18 Choreographer and AnimationHandler Integration

```mermaid
graph TD
    C[Choreographer] -->|CALLBACK_ANIMATION| AH[AnimationHandler.mFrameCallback]
    AH -->|doAnimationFrame| VA1[ValueAnimator 1]
    AH -->|doAnimationFrame| VA2[ValueAnimator 2]
    AH -->|doAnimationFrame| SA1[SpringAnimation 1]
    AH -->|doAnimationFrame| FA1[FlingAnimation 1]

    C -->|CALLBACK_ANIMATION| FC1[FrameCallback 1 - app registered]
    C -->|CALLBACK_ANIMATION| FC2[FrameCallback 2 - app registered]

    C -->|CALLBACK_TRAVERSAL| VRI[ViewRootImpl.doTraversal]
```

### 14.12.19 AnimationTime, No-Resync Mode, and Ravenwood Support

Android 17 QPR2 adds a dedicated animation clock in `Choreographer` and
`AnimationUtils` (`frameworks/base/core/java/android/view/animation/AnimationUtils.java:514-791`)
to reduce inter-frame jitter after missed frames:

- **No-resync frame path**: When `android.view.flags.Flags.noMoreResync()`
  (`frameworks/base/core/java/android/view/flags/view_flags.aconfig:199-203`,
  enabled in `trunk_staging`) is active,
  `doFrame()` delegates to `doFrameNoAnimationResync()`
  (`Choreographer.java:1151-1154, 1309-1410`).  On late VSYNCs,
  `AnimationTime.tick()` (`AnimationUtils.java:564-623`) steps forward by
  `mLastFrameIntervalNanos` instead of wall-clock time.  It resyncs only on
  severe or sustained jank (`JankHistory`).
- **Animation time API**: Behind `android.view.flags.Flags.FLAG_ANIMATION_TIME_API`
  (`frameworks/base/core/java/android/view/flags/view_flags.aconfig:302-307`),
  `FrameData.getAnimationTimeNanos()`
  (`Choreographer.java:1657-1661`) and `AnimationUtils.getAnimationTimeNanos()`
  (`AnimationUtils.java:205-208`) expose this stable timestamp.
  `FrameCallback.doFrame(long)` and `AnimationUtils.currentAnimationTimeMillis()`
  note deprecation for animation progress (`Choreographer.java:1537`).
- **Ravenwood host timing**: `Choreographer` (`Choreographer.java:99-100, 120-128, 169-177, 410-421`)
  replaces `getUseVsync()` with `false`, `getDefaultFrameDelay()` with `1` ms,
  and `getRefreshRate()` with `120` Hz on Ravenwood.  `Choreographer_ravenwood`
  (`frameworks/base/core/java/android/view/Choreographer_ravenwood.java:29-60`)
  uses a daemon `ScheduledExecutorService` to schedule `MSG_DO_FRAME` without
  blocking `Looper` idle detection.

---

## 14.13 Specialized Shell Animations

### 14.13.1 Shell Animation Infrastructure

The Shell process manages all system-level animations through a consistent
infrastructure.  Each subsystem (PIP, unfold, back, desktop) provides
animation handlers that integrate with the Shell's main thread and
transaction pipeline:

```mermaid
graph TD
    subgraph "Shell Animation Infrastructure"
        ME[Shell Main Executor] --> TC[TransactionPool]
        TC --> TXN[SurfaceControl.Transaction]
        TXN --> SF[SurfaceFlinger]

        ME --> DTH[DefaultTransitionHandler]
        ME --> PIP[PipTransition]
        ME --> BAC[BackAnimationController]
        ME --> UF[UnfoldTransitionHandler]
        ME --> DM[DesktopMixedTransitionHandler]
    end

    subgraph "Common Utilities"
        TAH[TransitionAnimationHelper]
        DSA[DefaultSurfaceAnimator]
        WT[WindowThumbnail]
    end

    DTH --> TAH
    DTH --> DSA
    DTH --> WT
```

All shell animations share:

1. **TransactionPool**: Reusable transaction objects to avoid allocation
2. **ValueAnimator**: Standard property animation for timing
3. **SurfaceControl operations**: Direct compositor-level transforms
4. **Jank monitoring**: Integration with InteractionJankMonitor
5. **Coroutine scopes**: `@ShellAnimationThread` injects both a `MainCoroutineDispatcher`
   and a `CoroutineScope` (`WMShellCoroutinesModule.kt:67-99`) for transition
   handlers.

### 14.13.2 Picture-in-Picture (PIP) Animations

The PIP animation system handles the unique requirements of transitioning
a window into and out of the PIP overlay:

Source: `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/pip2/animation/`

Key animations:

- **Enter PIP**: Full-screen window shrinks to PIP bounds with corner radius
- **Exit PIP**: PIP window expands back to full screen
- **PIP resize**: Smooth bounds change while in PIP mode
- **PIP dismiss**: Fade + scale down to dismiss point

The animations operate directly on `SurfaceControl` transactions for
smooth, compositor-level performance.

### 14.13.3 Unfold Animations

Source: `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/unfold/animation/`

Unfold animations handle the foldable device transitions:

- **Unfold**: Content scales and translates as the device opens
- **Fold**: Reverse of unfold
- **Half-fold**: Content adjusts for tabletop mode

These use `SurfaceControl` transforms driven by the hinge angle sensor,
providing real-time visual feedback as the user opens or closes the device.

### 14.13.4 Desktop Mode Animations

Desktop mode (freeform windowing) introduces window management animations:

- Window drag and resize with spring-based snapping
- Window minimize/maximize transitions
- Window tiling animations

### 14.13.5 Letterbox Animations

When an app is shown that does not support the current display aspect ratio, the system
applies letterbox bars. The system may animate the transition between
different letterbox states.

### 14.13.6 Dimmer Animations

`DimmerAnimationHelper` in the WM provides smooth dimming transitions
when a window needs a dim layer behind it (e.g., dialogs, split-screen
dividers).

### 14.13.7 Split-Screen Divider Animations

When entering or exiting split-screen mode, the divider bar animates
between its hidden and visible states.  The show animation is a
`ValueAnimator` alpha fade applied to the divider leash in
`StageCoordinator.applyDividerVisibility()`
(`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/splitscreen/StageCoordinator.java`);
hiding is applied immediately with no animation.  Spring physics does appear in the split package. It appears only for magnetic
snapping while the divider is *dragged*
(`common/split/MagneticDividerUtils.kt`), not for the enter/exit visibility
animation.

### 14.13.8 Letterbox Animation Details

Only one letterbox state change has a dedicated animation: reachability
moves (the user double-taps to shift a letterboxed app toward one edge).
These run as a `TRANSIT_MOVE_LETTERBOX_REACHABILITY` transition handled
by `LetterboxAnimationHandler`
(`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/compatui/letterbox/animations/LetterboxAnimationHandler.kt:77-94`).
It selects the Activity change (`isActivityChange()`) when
`Flags.appCompatRefactoringUseActivityLeashForLetterboxing()` is active.  It
then interpolates the letterbox surface bounds with a `RectEvaluator` over 500
ms.  Other letterbox state changes -- entering or
leaving letterbox, position changes, orientation changes -- are applied
without a dedicated letterbox animation.

### 14.13.9 App Launch Animation

The default app launch animation in Shell typically follows this sequence:

```mermaid
sequenceDiagram
    participant L as Launcher Surface
    participant A as App Surface
    participant BG as Background

    Note over L,BG: Transition starts
    L->>L: Alpha: 1.0 -> 0.0 (fade out)
    A->>A: Scale: 0.8 -> 1.0 (scale up)
    A->>A: Alpha: 0.0 -> 1.0 (fade in)
    A->>A: CornerRadius: large -> 0 (square off)
    Note over L,BG: Transition ends
```

The animation is customizable through window animation style attributes
in the app's theme.  Custom launchers can provide their own animations
through `RemoteTransition`.

### 14.13.10 Task-to-Task Animation

When switching between tasks (e.g., from Recents), the animation handles:

1. **Closing task**: Slides out or fades with scale-down
2. **Opening task**: Slides in or fades with scale-up
3. **Wallpaper**: Parallax effect if visible
4. **Navigation bar**: Fade between app-colored and default states

### 14.13.11 Recents Animation Integration

The Recents animation (swipe-up gesture) is a special case that gives the
Launcher temporary control of the entire surface hierarchy:

```mermaid
sequenceDiagram
    participant User as User Gesture
    participant SS as System Server
    participant Launcher as Launcher App

    User->>SS: Swipe-up gesture detected
    SS->>Launcher: onAnimationStart(RemoteAnimationTarget[])
    Launcher->>Launcher: Create and run custom animation
    loop gesture in progress
        User->>Launcher: onMotionEvent
        Launcher->>Launcher: Update surface positions/scales
        Launcher->>SS: SurfaceControl.Transaction
    end
    alt user releases to Recents
        Launcher->>Launcher: Animate to Recents overview
    else user releases to Home
        Launcher->>SS: finishRecentsAnimation(toHome)
    else user releases to app
        Launcher->>SS: finishRecentsAnimation(toApp)
    end
```

This gives the Launcher full creative control over the transition
animation, enabling custom Recents UI designs.

### 14.13.12 Animation Synchronization with SurfaceFlinger

All shell animations ultimately produce `SurfaceControl.Transaction`
objects that are applied atomically by SurfaceFlinger.  Key transaction
operations used:

| Operation | Purpose |
|---|---|
| `setPosition(x, y)` | Move the surface |
| `setScale(sx, sy)` | Scale the surface |
| `setAlpha(alpha)` | Set surface opacity |
| `setMatrix(a, b, c, d)` | Apply 2x2 transform matrix |
| `setCornerRadius(r)` | Round corners |
| `setBackgroundBlurRadius(r)` | Apply background blur |
| `setCrop(rect)` | Clip to rectangle |
| `setLayer(z)` | Set Z-order |
| `setRelativeLayer(ref, z)` | Z-order relative to another surface |
| `reparent(newParent)` | Move in the surface hierarchy |
| `show()` / `hide()` | Visibility |

Transactions are applied with `apply()`; a transaction can also request
presentation at (or after) a specific timestamp via
`setDesiredPresentTimeNanos(long)` for smoother timing.

---

## 14.14 Adaptive Refresh Rate and Frame Rate Hints

Android 17 continues the platform's push toward Adaptive Refresh Rate (ARR)
displays, where the panel's refresh rate is chosen per-frame rather than fixed.
For animations this matters directly. The smoother an animation needs to be,
the higher the frame rate the system should request. A slow drift can run at a
lower rate to save power.  Several APIs added or reworked in this
release let animation code participate in that decision instead of leaving the
refresh rate entirely to platform heuristics.

### 14.14.1 The Frame Rate Decision Problem

On a multi-refresh-rate (MRR) panel the display hops between a small set of
fixed rates (for example 60Hz and 120Hz).  On an ARR panel the achievable rate
is effectively continuous within a range, so the question is no longer "60 or
120?" but "what rate best matches the content's motion?"  Running a slow,
barely-moving animation at 120Hz wastes power; running a fast swipe at 60Hz
looks choppy.

The platform already infers a frame rate "category" from view invalidations, but
that heuristic cannot know how *fast* content is actually moving.  The Android 17 APIs close that gap. A view (or drawable) can tell the
framework an explicit preferred rate, a coarse category, or a velocity that
the system maps to a rate.

```mermaid
graph TD
    subgraph "Inputs the framework can use"
        V["View.setRequestedFrameRate()<br/>(explicit rate or category)"]
        FV["View.setFrameContentVelocity()<br/>(pixels per second)"]
        AIH["AnimatedImageDrawable<br/>frame rate hint (fps)"]
    end
    subgraph "Per-View resolution"
        V --> VP["View.votePreferredFrameRate()"]
        FV --> VP
        VP --> CAT["calculateFrameRateCategory()"]
    end
    CAT --> VRI["ViewRootImpl.votePreferredFrameRate()"]
    AIH --> CB["Drawable.Callback.onFrameRateHint()"]
    VRI --> SF["SurfaceControl / SurfaceFlinger<br/>frame rate selection"]
    CB --> SF
```

### 14.14.2 View Frame Rate Preferences

`View` exposes a public preferred-frame-rate API
(`frameworks/base/core/java/android/view/View.java`, lines 35674 and 35706):

```java
// Set an explicit rate, or one of the category constants
public void setRequestedFrameRate(float frameRate);
public float getRequestedFrameRate();
```

A positive `frameRate` is an explicit request in Hz; otherwise one of the
category sentinels (defined at lines 6047-6055) is passed:

| Constant | Value | Meaning |
|---|---|---|
| `REQUESTED_FRAME_RATE_CATEGORY_DEFAULT` | `Float.NaN` | Let the framework decide (default) |
| `REQUESTED_FRAME_RATE_CATEGORY_NO_PREFERENCE` | -1 | No opinion |
| `REQUESTED_FRAME_RATE_CATEGORY_LOW` | -2 | Slow/idle motion |
| `REQUESTED_FRAME_RATE_CATEGORY_NORMAL` | -3 | Standard UI motion |
| `REQUESTED_FRAME_RATE_CATEGORY_HIGH` | -4 | Fast/high-smoothness motion |

The preference is stored in `mPreferredFrameRate` and is only valid while the
view keeps invalidating; it does **not** propagate to child views of a
`ViewGroup`.  Internally, `votePreferredFrameRate()` and `calculateFrameRateCategory()`
(lines 35503 and 35459) combine the explicit preference with the view's
measured behavior. They forward the result to
`ViewRootImpl.votePreferredFrameRate()`. That method ultimately influences the
SurfaceControl frame rate vote.  These paths are guarded by the
`toolkit_set_frame_rate_read_only` and related flags in
`frameworks/base/core/java/android/view/flags/refresh_rate_flags.aconfig`.

A companion velocity API lets a view report how fast its content is scrolling.
This lets the framework pick a rate from motion, not from invalidation counts (`setFrameContentVelocity(float pixelsPerSecond)` /
`getFrameContentVelocity()`, lines 35630 and 35654, gated by the
`view_velocity_api` flag).

### 14.14.3 Velocity-to-Rate Mapping on the Display

The right rate for a given motion speed depends on the panel. Android 17
therefore adds a per-`Display` query that exposes the device's
velocity-to-rate curve (`frameworks/base/core/java/android/view/Display.java`,
line 1462):

```java
@NonNull
public List<FrameRateVelocityPoint> getFrameRateVelocityMapping();
```

Each `FrameRateVelocityPoint`
(`frameworks/base/core/java/android/view/FrameRateVelocityPoint.java`) pairs a
frame rate with the content velocity above which that rate becomes worthwhile:

```java
public final class FrameRateVelocityPoint implements Parcelable {
    public float getFramePerSecond();   // the rate
    public float getDpPerSecond();      // velocity threshold, in dp/s
}
```

Two details make this safe to use across devices:

1. The velocity is expressed in **dp per second** (it was renamed from
   pixels-per-second during development), so the mapping is density-independent.
2. The returned list is read-only and non-empty. It must be **re-queried**
whenever `DisplayListener#onDisplayChanged` fires. For example, a foldable can
move content between its inner and outer screens, and each screen has its own
mapping.  The `Display` object caches the list in
   `mCachedFrameRateVelocityMapping` and refreshes it on display change.

The mapping connects an animation's known velocity (from a fling, spring, or
scroll) to the rate. The app should request that rate through the View APIs
above.

### 14.14.4 AnimatedImageDrawable Frame Rate Hints

Animated images (GIF/WebP) decode at their own intrinsic frame rate, which the
toolkit cannot infer from invalidations.  Android 17 lets `AnimatedImageDrawable` push that rate up to its host. The
display can then run at the image's real cadence instead of a guessed one (`frameworks/base/graphics/java/android/graphics/drawable/AnimatedImageDrawable.java`).

When `start()` runs on a thread with a `Looper`, native code reports the decoded
fps through a callback. The drawable forwards the callback to its `Callback`:

```java
// AnimatedImageDrawable.java, lines 471-473 and 618-628
if (Looper.myLooper() != null) {
    nSetOnFrameRateHintListener(mState.mNativePtr, new WeakReference<>(this));
}
// ... native -> callOnFrameRateHint -> cb.onFrameRateHint(drawable, fps);
```

The receiving end is a new default method on `Drawable.Callback`
(`frameworks/base/graphics/java/android/graphics/drawable/Drawable.java`,
line 443):

```java
default void onFrameRateHint(@NonNull Drawable source, float fps) {}
```

A `View` that hosts the drawable can implement `onFrameRateHint()` to
translate the reported fps into a `setRequestedFrameRate()` call. An animated
sticker that plays at, say, 24fps then no longer forces the panel to a higher
rate.  The "must be on a Looper thread" requirement is deliberate. The listener is
dispatched onto the host's message loop. A drawable decoded on a worker
without a Looper therefore does not register the hint.

### 14.14.5 RenderThread and the Animation Timestamp

The HWUI and surface-animation paths discussed in §14.10 and §14.6 remain the
key to jank-free motion. Android 17 tightens the timing contract between them
and the compositor. Changes in this release pass the exact timestamp used to
compute an animation's value down to HWUI and SurfaceFlinger. This is the "plumb
animation time to SF" work in the 16->17 changeset. The value sampled on the
RenderThread and the time the frame is actually latched then agree.

This matters most on ARR panels, where the presentation time is not a fixed
interval after VSYNC. The compositor receives the real animation timestamp. It
can then pick a refresh rate and present time that match the motion the
animator computed, rather than approximating it.

The takeaway for app authors is unchanged in spirit but sharper in Android 17.
Prefer RenderThread-backed animations (`ViewPropertyAnimator`,
`AnimatedVectorDrawable`) for smoothness. When you know how fast your content
is moving, give that information to the platform through the frame rate and
velocity APIs. An adaptive display can then spend power only where motion
warrants it.

---

## 14.15 Runtime Motion and Spring Tuning (Tunable)

Android 17 QPR2 adds a shared runtime parameter-tuning library under
`frameworks/libs/systemui/tunable/`.  It lets SystemUI and Compose components
tweak motion timings, layout thresholds, and spring physics live on device
without rebuilding binaries.

### 14.15.1 Build-Time Schema and Code Generation

Developers declare tunable units in `.proto` files using custom options from
`frameworks/libs/systemui/tunable/src/schema/proto/tunables.proto:11-21`
(`tunable_unit`, `tunable_field`, `tunable_number`, and `tunable_message`).
Reusable spring definitions live in `src/types/proto/springs.proto:23-66`.
Each proto pairs with a `.defaults.txtpb` text-format defaults file.

Soong build rules inheriting `tunable_definitions_gen_defaults`
(`frameworks/libs/systemui/tunable/Android.bp:61-80`) invoke
`tools/definitions_generator.py` alongside `aprotoc`.  The generator packs Java
lite proto classes and generated Kotlin bindings into one `.srcjar`
(`definitions_generator.py:114-149`).  For each unit, it emits a
`TunableDefinitionImpl` holding embedded `TunableSchema` bytes, a
`TunableRegistry.<unitName>` property, and a `@Composable` `<unitName>AsState()`
function.

### 14.15.2 Tunable Build and Runtime Architecture

```mermaid
flowchart TD
    Proto["Component .proto + .defaults.txtpb"] --> Gen["definitions_generator.py + aprotoc"]
    Gen --> Def["TunableDefinitionImpl + unitAsState()"]
    Def --> Factory{"createTunableRegistry()"}
    Factory -->|"Flags.tunable() and eng/userdebug"| Settings["SettingsRepository"]
    Factory -->|"Default or user build"| Static["StaticRepository (compiled defaults)"]
    Settings -->|"observes tunable_{id}"| SG["Settings.Global"]
    Settings -->|"writes {id}.tunable_schema.binarypb"| Files["Device-protected files/tunables/"]
    Settings --> Compose["LocalTunableRegistry + Compose State"]
    Static --> Compose
```

### 14.15.3 Flag Gating, Settings Persistence, and Fallbacks

`createTunableRegistry()` (`TunableValue.kt:84-96`) enables live tuning only
when `com.android.systemui.shared.Flags.tunable()`
(`frameworks/libs/systemui/aconfig/systemui.aconfig:239-243`) is true **and**
`(Build.IS_ENG || Build.IS_USERDEBUG)` holds (`TunableValue.kt:89`).  Because
`tunable` is disabled by default in `cp4a`, production `user` builds and
default configurations select `StaticRepository` (`StaticRepository.kt:29-37`).
`StaticRepository` returns `TunableDefinitionImpl` directly so reads incur no
I/O and return compiled defaults.

When active, `SettingsRepository` (`SettingsRepository.kt:48-210`) watches
`Settings.Global.CONTENT_URI` via a `ContentObserver` (`:60`).  Each unit's
value lives under key `"tunable_<id>"` (`:112`) as a URL-safe Base64-encoded
`TunableValue` proto (`src/persisted/proto/tunable_schema.proto:8-14`) holding
a `TunableVersion` (`revision`) and `google.protobuf.Any` payload.  If a stored
value's revision does not match the compiled schema, `parseValueOrNull()`
rejects it and falls back to the default (`SettingsRepository.kt:188-207`).
`SettingsRepository` also writes each unit's `TunableSchema` binary proto to
device-protected storage under `files/tunables/<id>.tunable_schema.binarypb`
(`SettingsRepository.kt:55-56, 151-168`).

### 14.15.4 Spring Parameters and SystemUI Integration

`SpringParameters` (`src/types/proto/springs.proto:23-43`) encodes either a
Material 3 `MaterialToken` (`STANDARD` or `EXPRESSIVE` scheme with `DEFAULT`,
`FAST`, or `SLOW` speed) or `Custom` raw `damping_ratio` and `stiffness`
floats.  Compose helpers in `Springs.kt:32-123` (`rememberSpatialSpringSpec()`,
`rememberEffectsSpringSpec()`, and `createSpringSpec()`) resolve tokens against
the ambient Material `MotionScheme` or build a raw `SpringSpec`.

SystemUI binds `TunableRegistry` as a `@SysUISingleton` in `TunableModule`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/tunable/TunableModule.kt:33-43`)
and provides `LocalTunableRegistry` (`CompositionLocal.kt:23`) in
`SceneWindowRootViewBinder.kt:453`.  Android 17 QPR2 uses this pipeline for QS
tile reveal curves (`frameworks/base/packages/SystemUI/tunable/qs_tile_reveal.proto:23-26`,
read in `Tile.kt:196`).  Compose overscroll and fling springs also use it
(`frameworks/base/packages/SystemUI/compose/core/tunables/overscroll_gesture.proto:24-41`,
read in `OverscrollGestureTunable.kt:30-33` and `SwipeAnimation.kt:119`).

---

## 14.16 Try It

### 14.16.1 Property Animation: Bouncing Ball

Create a simple property animation that bounces a view:

```java
// In an Activity
View ball = findViewById(R.id.ball);

// Method 1: ValueAnimator with manual update
ValueAnimator animator = ValueAnimator.ofFloat(0f, 500f);
animator.setDuration(1000);
animator.setInterpolator(new BounceInterpolator());
animator.addUpdateListener(animation -> {
    float value = (float) animation.getAnimatedValue();
    ball.setTranslationY(value);
});
animator.start();

// Method 2: ObjectAnimator (preferred)
ObjectAnimator objectAnimator = ObjectAnimator.ofFloat(
    ball, View.TRANSLATION_Y, 0f, 500f);
objectAnimator.setDuration(1000);
objectAnimator.setInterpolator(new BounceInterpolator());
objectAnimator.start();

// Method 3: ViewPropertyAnimator (most concise)
ball.animate()
    .translationY(500f)
    .setDuration(1000)
    .setInterpolator(new BounceInterpolator())
    .start();
```

### 14.16.2 Shared Element Activity Transition

In the calling Activity:

```java
// Define shared element
ImageView imageView = findViewById(R.id.shared_image);
imageView.setTransitionName("hero_image");

// Launch with shared element
ActivityOptions options = ActivityOptions.makeSceneTransitionAnimation(
    this, imageView, "hero_image");
startActivity(intent, options.toBundle());
```

In the called Activity:

```java
// In onCreate, before setContentView
getWindow().requestFeature(Window.FEATURE_ACTIVITY_TRANSITIONS);
getWindow().setSharedElementEnterTransition(new ChangeImageTransform());

// In layout XML
<ImageView
    android:id="@+id/detail_image"
    android:transitionName="hero_image" />
```

### 14.16.3 SpringAnimation for Natural Motion

```java
View view = findViewById(R.id.springy_view);

// Create a spring animation on translationY
SpringAnimation springAnim = new SpringAnimation(
    view, DynamicAnimation.TRANSLATION_Y, 0f);

// Configure the spring
SpringForce spring = new SpringForce(0f)
    .setDampingRatio(SpringForce.DAMPING_RATIO_MEDIUM_BOUNCY)
    .setStiffness(SpringForce.STIFFNESS_LOW);
springAnim.setSpring(spring);

// Start with velocity from a fling gesture
springAnim.setStartVelocity(velocityFromFling);
springAnim.start();
```

### 14.16.4 Multi-Property AnimatorSet

```java
View card = findViewById(R.id.card);

ObjectAnimator fadeIn = ObjectAnimator.ofFloat(card, View.ALPHA, 0f, 1f);
ObjectAnimator slideUp = ObjectAnimator.ofFloat(card, View.TRANSLATION_Y, 200f, 0f);
ObjectAnimator scaleX = ObjectAnimator.ofFloat(card, View.SCALE_X, 0.8f, 1f);
ObjectAnimator scaleY = ObjectAnimator.ofFloat(card, View.SCALE_Y, 0.8f, 1f);

AnimatorSet enterSet = new AnimatorSet();
enterSet.playTogether(fadeIn, slideUp, scaleX, scaleY);
enterSet.setDuration(350);
enterSet.setInterpolator(new DecelerateInterpolator());
enterSet.start();
```

### 14.16.5 Transition Framework: Scene Change

```java
ViewGroup sceneRoot = findViewById(R.id.scene_root);

// Create a transition
TransitionSet transition = new TransitionSet();
transition.addTransition(new Fade(Fade.OUT));
transition.addTransition(new ChangeBounds());
transition.addTransition(new Fade(Fade.IN));
transition.setOrdering(TransitionSet.ORDERING_SEQUENTIAL);

// Begin delayed transition (in-place)
TransitionManager.beginDelayedTransition(sceneRoot, transition);

// Now modify the view hierarchy
View viewToMove = findViewById(R.id.movable);
ViewGroup.LayoutParams params = viewToMove.getLayoutParams();
params.width = ViewGroup.LayoutParams.MATCH_PARENT;
viewToMove.setLayoutParams(params);
// The framework automatically captures end values and animates!
```

### 14.16.6 Tracing Animations with Perfetto

To capture animation frame timing in Perfetto:

```bash
# Record a Perfetto trace with animation-relevant categories
adb shell perfetto \
    -c - --txt \
    -o /data/misc/perfetto-traces/animation_trace.pb \
    <<EOF
buffers: {
    size_kb: 63488
    fill_policy: DISCARD
}
data_sources: {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "sched/sched_switch"
            ftrace_events: "power/suspend_resume"
            atrace_categories: "view"
            atrace_categories: "am"
            atrace_categories: "wm"
            atrace_categories: "gfx"
            atrace_categories: "input"
            atrace_apps: "your.app.package"
        }
    }
}
duration_ms: 10000
EOF
```

There is no dedicated `anim` atrace category -- Choreographer's `animation`
slice and ObjectAnimator's `animator:<property>` slice are both emitted
under the `view` category.

Key Perfetto tracks to examine:

| Track | What to Look For |
|---|---|
| `Choreographer#doFrame` | Frame timing, callback durations |
| `animator:XXX` | Individual animator updates |
| `animation` | Atrace section for animation callbacks |
| `RenderThread` | Native HWUI animation ticks |
| `SurfaceFlinger` | Composition timing |

Things to look for in the trace:

1. **Frame drops**: Gaps in the Choreographer doFrame track indicate skipped
   frames.

2. **Long animation callbacks**: If the ANIMATION callback phase takes more
   than 2-3ms, consider moving work off the UI thread.

3. **RenderThread stalls**: If RenderThread is blocked waiting for the UI
   thread, the staging sync is bottlenecked.

4. **VSYNC alignment**: Animation property updates should happen in the
   ANIMATION callback and be reflected in the same frame's TRAVERSAL pass.

### 14.16.7 Debugging Animation Issues

Common diagnostic tools and techniques:

```bash
# Enable animation duration scale via adb
adb shell settings put global animator_duration_scale 10.0  # 10x slowdown

# Reset to normal
adb shell settings put global animator_duration_scale 1.0

# Disable all animations (useful for testing)
adb shell settings put global animator_duration_scale 0
adb shell settings put global window_animation_scale 0
adb shell settings put global transition_animation_scale 0

# Dump running animations
adb shell dumpsys window animator

# Show surface update rectangles
adb shell setprop debug.hwui.show_dirty_regions true
```

### 14.16.8 AnimatedVectorDrawable in Practice

Create an animated checkmark that draws itself:

**res/drawable/ic_check.xml** (VectorDrawable):
```xml
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp" android:height="24dp"
    android:viewportWidth="24" android:viewportHeight="24">
    <path
        android:name="check"
        android:pathData="M4.8,13.4 L9,17.6 L19.6,7"
        android:strokeColor="#4CAF50"
        android:strokeWidth="2"
        android:strokeLineCap="round"
        android:trimPathEnd="0"/>
</vector>
```

**res/drawable/avd_check.xml** (AnimatedVectorDrawable):
```xml
<animated-vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:drawable="@drawable/ic_check">
    <target
        android:name="check"
        android:animation="@animator/draw_check"/>
</animated-vector>
```

**res/animator/draw_check.xml**:
```xml
<objectAnimator xmlns:android="http://schemas.android.com/apk/res/android"
    android:propertyName="trimPathEnd"
    android:valueFrom="0"
    android:valueTo="1"
    android:duration="500"
    android:interpolator="@android:interpolator/fast_out_slow_in"/>
```

In code:
```java
ImageView imageView = findViewById(R.id.check_image);
imageView.setImageResource(R.drawable.avd_check);
AnimatedVectorDrawable avd = (AnimatedVectorDrawable) imageView.getDrawable();
avd.start();
```

### 14.16.9 Custom TypeEvaluator for Complex Types

For custom types, implement `TypeEvaluator`:

```java
public class PointEvaluator implements TypeEvaluator<Point> {
    @Override
    public Point evaluate(float fraction, Point startValue, Point endValue) {
        return new Point(
            (int)(startValue.x + fraction * (endValue.x - startValue.x)),
            (int)(startValue.y + fraction * (endValue.y - startValue.y))
        );
    }
}

// Usage:
ValueAnimator animator = ValueAnimator.ofObject(
    new PointEvaluator(),
    new Point(0, 0),
    new Point(500, 500));
animator.addUpdateListener(anim -> {
    Point p = (Point) anim.getAnimatedValue();
    view.setX(p.x);
    view.setY(p.y);
});
animator.setDuration(1000);
animator.start();
```

### 14.16.10 Keyframe Animation for Complex Timing

Create multi-segment animations with different timing per segment:

```java
Keyframe kf0 = Keyframe.ofFloat(0f, 0f);
Keyframe kf1 = Keyframe.ofFloat(0.3f, 200f);  // 30% of duration
kf1.setInterpolator(new AccelerateInterpolator());
Keyframe kf2 = Keyframe.ofFloat(0.7f, 150f);  // 70% of duration
kf2.setInterpolator(new DecelerateInterpolator());
Keyframe kf3 = Keyframe.ofFloat(1f, 300f);     // 100% of duration

PropertyValuesHolder pvh = PropertyValuesHolder.ofKeyframe(
    View.TRANSLATION_Y, kf0, kf1, kf2, kf3);
ObjectAnimator animator = ObjectAnimator.ofPropertyValuesHolder(view, pvh);
animator.setDuration(1500);
animator.start();
```

### 14.16.11 Reading Animation State from Dumpsys

The WindowManager dumpsys provides animation state information:

```bash
# Dump WindowAnimator / animation state
adb shell dumpsys window animator

# Dump all window state (includes surfaces and containers)
adb shell dumpsys window -a

# Dump per-display container state
adb shell dumpsys window displays

# Shell transition state
adb shell dumpsys activity service SystemUIService WMShell
```

Key fields to examine:

- `mLeash` -- The SurfaceControl used for animation
- `mAnimation` -- The active AnimationAdapter
- `mPendingAnimations` / `mRunningAnimations` -- In SurfaceAnimationRunner

### 14.16.12 Animation Performance Best Practices

1. **Prefer `ViewPropertyAnimator`** for simple view animations. One animator
batches all requested properties and applies them through direct setters with
no reflection. This gives the lowest per-frame overhead of the Java animators
(it still runs on the UI thread, though).

2. **Avoid allocations in update listeners**.  `AnimatorUpdateListener` runs
   every frame; allocating objects there triggers GC pauses.

3. **Use `DynamicAnimation` for gesture-driven motion**.  Springs and flings
   produce more natural results than fixed-duration animators when following
   user input.

4. **Cancel animations when views are detached**.  Leaked animations waste
   CPU and can crash when updating detached views.

5. **Batch property changes**.  Multiple `ObjectAnimator` instances on the
   same view can be combined into one `ViewPropertyAnimator` call or one
   `AnimatorSet` to reduce overhead.

6. **Profile with Perfetto**, not just visual inspection.  A 60fps animation
   that drops occasional frames is invisible to the eye but measurable in
   traces.

### 14.16.13 ViewPropertyAnimator for Concise View Animation

`ViewPropertyAnimator` provides the most concise API for common View
animations.  It is accessed through `view.animate()` and returns a builder:

```java
view.animate()
    .translationX(100f)
    .translationY(200f)
    .scaleX(1.5f)
    .scaleY(1.5f)
    .alpha(0.5f)
    .rotation(45f)
    .setDuration(500)
    .setInterpolator(new OvershootInterpolator())
    .setStartDelay(100)
    .withStartAction(() -> Log.d("Anim", "Started"))
    .withEndAction(() -> Log.d("Anim", "Ended"))
    .start();
```

Under the hood, `ViewPropertyAnimator` drives a single `ValueAnimator` on the
UI thread. That animator batches all the requested properties into one
animator (not one animator per property). This keeps per-frame overhead low
for view property animations.

### 14.16.14 Gesture-Driven Animation with SpringAnimation

Implement a draggable view that springs back to its original position:

```java
View draggable = findViewById(R.id.draggable);
float startX = draggable.getX();
float startY = draggable.getY();

SpringAnimation springX = new SpringAnimation(draggable, DynamicAnimation.X, startX);
springX.getSpring()
    .setDampingRatio(SpringForce.DAMPING_RATIO_MEDIUM_BOUNCY)
    .setStiffness(SpringForce.STIFFNESS_MEDIUM);

SpringAnimation springY = new SpringAnimation(draggable, DynamicAnimation.Y, startY);
springY.getSpring()
    .setDampingRatio(SpringForce.DAMPING_RATIO_MEDIUM_BOUNCY)
    .setStiffness(SpringForce.STIFFNESS_MEDIUM);

draggable.setOnTouchListener((v, event) -> {
    switch (event.getAction()) {
        case MotionEvent.ACTION_DOWN:
            springX.cancel();
            springY.cancel();
            break;
        case MotionEvent.ACTION_MOVE:
            v.setX(event.getRawX() - v.getWidth() / 2f);
            v.setY(event.getRawY() - v.getHeight() / 2f);
            break;
        case MotionEvent.ACTION_UP:
            // Calculate velocity from VelocityTracker
            springX.setStartVelocity(velocityX);
            springY.setStartVelocity(velocityY);
            springX.start();
            springY.start();
            break;
    }
    return true;
});
```

### 14.16.15 Transition Framework with Scenes

Build a two-scene transition with XML scenes:

**res/layout/scene_a.xml**:
```xml
<FrameLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:id="@+id/scene_root"
    android:layout_width="match_parent"
    android:layout_height="match_parent">

    <View
        android:id="@+id/box"
        android:layout_width="100dp"
        android:layout_height="100dp"
        android:layout_gravity="start|top"
        android:background="#FF4081"
        android:transitionName="box"/>
</FrameLayout>
```

**res/layout/scene_b.xml**:
```xml
<FrameLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:id="@+id/scene_root"
    android:layout_width="match_parent"
    android:layout_height="match_parent">

    <View
        android:id="@+id/box"
        android:layout_width="200dp"
        android:layout_height="200dp"
        android:layout_gravity="end|bottom"
        android:background="#3F51B5"
        android:transitionName="box"/>
</FrameLayout>
```

In code:
```java
ViewGroup sceneRoot = findViewById(R.id.scene_root);
Scene sceneA = Scene.getSceneForLayout(sceneRoot, R.layout.scene_a, this);
Scene sceneB = Scene.getSceneForLayout(sceneRoot, R.layout.scene_b, this);

// Custom transition with arc motion
TransitionSet transition = new TransitionSet();
ChangeBounds changeBounds = new ChangeBounds();
changeBounds.setPathMotion(new ArcMotion());
changeBounds.setDuration(500);
transition.addTransition(changeBounds);
transition.addTransition(new Recolor().setDuration(500));

// Toggle between scenes
boolean isSceneA = true;
button.setOnClickListener(v -> {
    isSceneA = !isSceneA;
    TransitionManager.go(isSceneA ? sceneA : sceneB, transition);
});
```

This produces a smooth animation where the box follows an arc path from
top-left to bottom-right while simultaneously changing color and size.

### 14.16.16 FlingAnimation for Scroll-Like Motion

```java
View card = findViewById(R.id.card);

// Create a fling animation with friction
FlingAnimation fling = new FlingAnimation(card, DynamicAnimation.TRANSLATION_X);
fling.setFriction(1.1f);  // Higher = more friction, slower
fling.setMinValue(-500f);   // Clamp to prevent going off screen
fling.setMaxValue(500f);

// Start from a velocity tracker (e.g., from a gesture)
VelocityTracker tracker = VelocityTracker.obtain();
// ... add motion events ...
tracker.computeCurrentVelocity(1000); // pixels per second
fling.setStartVelocity(tracker.getXVelocity());
fling.start();

// Chain with spring to snap to grid after fling
fling.addEndListener((animation, canceled, value, velocity) -> {
    if (!canceled) {
        float snapTarget = Math.round(value / 100f) * 100f;
        SpringAnimation spring = new SpringAnimation(card,
            DynamicAnimation.TRANSLATION_X, snapTarget);
        spring.setStartVelocity(velocity);
        spring.getSpring()
            .setStiffness(SpringForce.STIFFNESS_MEDIUM)
            .setDampingRatio(SpringForce.DAMPING_RATIO_MEDIUM_BOUNCY);
        spring.start();
    }
});
```

### 14.16.17 Custom Interpolator

Build a custom interpolator that combines ease-in with a bounce:

```java
public class EaseInBounceInterpolator extends BaseInterpolator
        implements NativeInterpolator {

    @Override
    public float getInterpolation(float t) {
        if (t < 0.6f) {
            // Ease-in for first 60%
            float normalized = t / 0.6f;
            return 0.6f * (normalized * normalized * normalized);
        } else {
            // Bounce for last 40%
            float normalized = (t - 0.6f) / 0.4f;
            float bounce = (float)(Math.sin(normalized * Math.PI * 3) *
                (1f - normalized) * 0.15f);
            return 0.6f + 0.4f * normalized + bounce;
        }
    }

    @Override
    public long createNativeInterpolator() {
        // For HWUI support, would need native implementation
        // For now, fall back to Java-side interpolation
        return 0;
    }
}
```

### 14.16.18 Window Insets Animation

Animate keyboard appearance with WindowInsetsAnimation (API 30+):

```java
// In Activity or Fragment
view.setWindowInsetsAnimationCallback(
    new WindowInsetsAnimation.Callback(DISPATCH_MODE_STOP) {
        @Override
        public void onPrepare(@NonNull WindowInsetsAnimation animation) {
            // Capture pre-animation state
        }

        @NonNull
        @Override
        public WindowInsets onProgress(@NonNull WindowInsets insets,
                @NonNull List<WindowInsetsAnimation> runningAnimations) {
            // Find the keyboard animation
            for (WindowInsetsAnimation anim : runningAnimations) {
                if ((anim.getTypeMask() & WindowInsets.Type.ime()) != 0) {
                    float progress = anim.getInterpolatedFraction();
                    // Translate view to follow keyboard
                    float offset = insets.getInsets(WindowInsets.Type.ime()).bottom;
                    view.setTranslationY(-offset * progress);
                }
            }
            return insets;
        }

        @Override
        public void onEnd(@NonNull WindowInsetsAnimation animation) {
            // Animation complete, clean up
            view.setTranslationY(0);
        }
    });
```

### 14.16.19 Multi-Property Physics Animation

Chain spring animations for a natural "rubber band" effect:

```java
View bubble = findViewById(R.id.bubble);

// X spring - tracks finger X
SpringAnimation springX = new SpringAnimation(bubble, DynamicAnimation.TRANSLATION_X);
springX.getSpring()
    .setStiffness(SpringForce.STIFFNESS_LOW)
    .setDampingRatio(SpringForce.DAMPING_RATIO_LOW_BOUNCY);

// Y spring - tracks finger Y with different stiffness
SpringAnimation springY = new SpringAnimation(bubble, DynamicAnimation.TRANSLATION_Y);
springY.getSpring()
    .setStiffness(SpringForce.STIFFNESS_VERY_LOW)
    .setDampingRatio(SpringForce.DAMPING_RATIO_LOW_BOUNCY);

// Scale spring - grows on touch
SpringAnimation springScale = new SpringAnimation(bubble, DynamicAnimation.SCALE_X);
springScale.getSpring()
    .setStiffness(SpringForce.STIFFNESS_MEDIUM)
    .setDampingRatio(SpringForce.DAMPING_RATIO_HIGH_BOUNCY);

// Link scale X and Y
springScale.addUpdateListener((anim, value, velocity) -> {
    bubble.setScaleY(value);
});

bubble.setOnTouchListener((v, event) -> {
    switch (event.getAction()) {
        case MotionEvent.ACTION_DOWN:
            springX.animateToFinalPosition(event.getRawX() - v.getWidth() / 2f);
            springY.animateToFinalPosition(event.getRawY() - v.getHeight() / 2f);
            springScale.animateToFinalPosition(1.3f);
            break;
        case MotionEvent.ACTION_MOVE:
            springX.animateToFinalPosition(event.getRawX() - v.getWidth() / 2f);
            springY.animateToFinalPosition(event.getRawY() - v.getHeight() / 2f);
            break;
        case MotionEvent.ACTION_UP:
            springX.animateToFinalPosition(0f);
            springY.animateToFinalPosition(0f);
            springScale.animateToFinalPosition(1.0f);
            break;
    }
    return true;
});
```

### 14.16.20 Perfetto Trace Analysis Walkthrough

After capturing a trace with animation categories, open it in
ui.perfetto.dev and look for these patterns:

**Healthy Animation Frame**:
```
|--- Choreographer#doFrame (16.6ms) ---|
|-- INPUT (0.5ms) --|
|-- ANIMATION (1.2ms) --|
|-- TRAVERSAL (8ms) --|
|-- COMMIT (0.1ms) --|
```

**Janky Animation Frame**:
```
|--- Choreographer#doFrame (45ms) ---|
|-- INPUT (0.5ms) --|
|-- ANIMATION (1.2ms) --|
|-- TRAVERSAL (35ms) --|  <-- Heavy layout causing jank
|-- COMMIT (0.3ms) --|     <-- Post-traversal commit phase
```

**RenderThread Animation (no UI thread involvement)**:
```
UI Thread: (idle)
RenderThread:
|-- syncFrameState --|
|-- AnimatorManager.animate (0.2ms) --|
|-- drawRenderNode --|
```

Key metrics to track:

- Frame-to-frame time (should be ~16.6ms at 60Hz, ~8.3ms at 120Hz)
- ANIMATION callback duration (should be < 2ms)
- Time between ANIMATION callback and frame presentation

---

## Summary

Android's animation system spans four generations of Java APIs, a native
RenderThread engine, and a Shell process animation coordinator:

| Layer | Key Class | Thread | Scope |
|---|---|---|---|
| View Animation | `Animation` | UI | Visual-only transforms |
| Property Animation | `ValueAnimator`, `ObjectAnimator` | UI | Real property changes |
| Transition Framework | `Transition`, `TransitionManager` | UI | Scene-change choreography |
| Shell Transitions | `Transitions`, `DefaultTransitionHandler` | Shell | Cross-window WM transitions |
| Physics Animation | `SpringAnimation`, `FlingAnimation` | UI | Force-driven motion |
| HWUI Animation | `BaseRenderNodeAnimator` | RenderThread | Jank-free RenderNode properties |
| Predictive Back | `BackAnimationController` | Shell | Gesture-driven back previews |

Choreographer ties it all together, receiving VSYNC from the display and
dispatching the ordered callback chain (INPUT -> ANIMATION ->
INSETS_ANIMATION -> TRAVERSAL -> COMMIT) that produces each frame.

The evolution from View Animation's matrix-only transforms to the Shell
Transition system's coordinated cross-window animations reflects Android's
journey. That journey went from single-window phone UI to multi-window,
foldable, desktop-class computing.  Understanding each layer's role and limitations is essential for
building smooth, responsive Android applications.

### Historical Evolution Timeline

```mermaid
flowchart TB
    subgraph E1["API 1-10: Legacy View & Frame Animations"]
        direction LR
        Y2008["2008<br/>View Animation<br/>(AlphaAnimation,<br/>TranslateAnimation, etc.)"] --> Y2009["2009<br/>LayoutAnimationController"] --> Y2010["2010<br/>AnimationDrawable<br/>improvements"]
    end

    subgraph E2["API 11-20: Property, Transition & RenderThread"]
        direction LR
        Y2011["2011<br/>Property Animation<br/>(ValueAnimator,<br/>ObjectAnimator)"] --> Y2012["2012<br/>LayoutTransition<br/>improvements"] --> Y2013["2013<br/>Transition Framework<br/>(Scene, TransitionManager)"] --> Y2014A["2014<br/>Material transitions,<br/>shared elements,<br/>PathInterpolator"] --> Y2014B["2014<br/>HWUI RenderThread<br/>animations"]
    end

    subgraph E3["API 21-30: Physics, Surface Leashes & Insets"]
        direction LR
        Y2016A["2016<br/>AnimatedVectorDrawable<br/>on RenderThread (API 25)"] --> Y2016B["2016<br/>Physics-based animations<br/>(SpringAnimation,<br/>FlingAnimation)"] --> Y2017["2017<br/>SurfaceAnimator leash<br/>pattern in WM"] --> Y2019["2019<br/>WindowInsetsAnimation"] --> Y2020["2020<br/>WindowManager<br/>refactoring"]
    end

    subgraph E4["API 31+: Shell Transitions, Predictive Back & ARR"]
        direction LR
        Y2021["2021<br/>Shell Transitions<br/>architecture"] --> Y2022["2022<br/>Predictive Back<br/>animations"] --> Y2023["2023<br/>Predictive Back<br/>cross-activity/task"] --> Y2024["2024<br/>Enhanced foldable<br/>animations, desktop mode"] --> Y2025["2025<br/>Adaptive refresh rate APIs,<br/>animation timestamp to SF"] --> Y2026["2026<br/>Tunable motion configs,<br/>AnimationLeakDetector,<br/>Choreographer AnimationTime"]
    end

    E1 --> E2 --> E3 --> E4

    style E1 fill:#e8f5e9,stroke:#2e7d32,color:#1b5e20
    style E2 fill:#e3f2fd,stroke:#1565c0,color:#0d47a1
    style E3 fill:#fff3e0,stroke:#ef6c00,color:#e65100
    style E4 fill:#ede7f6,stroke:#4527a0,color:#311b92

    classDef era1 fill:#c8e6c9,stroke:#2e7d32,color:#1b1b1b
    classDef era2 fill:#bbdefb,stroke:#1565c0,color:#1b1b1b
    classDef era3 fill:#ffe0b2,stroke:#ef6c00,color:#1b1b1b
    classDef era4 fill:#d1c4e9,stroke:#4527a0,color:#1b1b1b

    class Y2008,Y2009,Y2010 era1
    class Y2011,Y2012,Y2013,Y2014A,Y2014B era2
    class Y2016A,Y2016B,Y2017,Y2019,Y2020 era3
    class Y2021,Y2022,Y2023,Y2024,Y2025,Y2026 era4
```

### Decision Guide: Which Animation API to Use

```mermaid
flowchart TD
    A[Need to animate] --> B{What are you animating?}
    B -->|View properties| C{Simple or complex?}
    B -->|Arbitrary object properties| D[ObjectAnimator]
    B -->|VectorDrawable paths| E[AnimatedVectorDrawable]
    B -->|View hierarchy changes| F[Transition Framework]
    B -->|Activity/Fragment enter/exit| G[Activity Transitions]
    B -->|Response to gesture| H[SpringAnimation / FlingAnimation]
    B -->|Window-level system animation| I[Shell Transitions]

    C -->|Simple: alpha, translate, scale| J[ViewPropertyAnimator]
    C -->|Complex: multiple properties, timing| K[AnimatorSet]

    J --> L[Runs on UI thread - lowest per-frame overhead]
    D --> M[Runs on UI thread]
    E --> N[Runs on RenderThread API 25+]
    F --> O[Automatic diffing]
    G --> P[Cross-activity coordination]
    H --> Q[No fixed duration - physics based]
    I --> R[Cross-window SurfaceControl]
    K --> M
```

### Animation and Accessibility

Android's animation system integrates with accessibility services in
several important ways:

1. **Duration scale of 0 disables all animations**: When `animator_duration_scale`
   is 0, `ValueAnimator.areAnimatorsEnabled()` returns false.  Apps should
   check this and skip to final states immediately.

2. **Reduce motion preference**: Starting in Android 12, apps can detect
   the "Remove animations" accessibility setting and adjust their animation
   strategy accordingly.

3. **Transition suppression**: The Transition Framework respects the
   animation scale.  When animations are disabled, transitions complete
   instantly.

4. **TalkBack integration**: Screen reader users benefit from reduced
   motion, as animations can interfere with focus traversal and content
   announcements.

Best practice:

```java
if (!ValueAnimator.areAnimatorsEnabled()) {
    // Skip to final state immediately
    view.setAlpha(1f);
    view.setTranslationX(0f);
} else {
    // Run normal animation
    view.animate().alpha(1f).translationX(0f).start();
}
```

### Thread Safety Considerations

The animation system has specific threading requirements:

| Component | Thread Requirement |
|---|---|
| ValueAnimator.start() | Must be called on a Looper thread |
| ObjectAnimator | Same as ValueAnimator; setter called on same thread |
| ViewPropertyAnimator | Must be called on UI thread |
| RenderThread animations | Initiated from UI thread, run on RenderThread |
| SurfaceAnimationRunner | Runs on SurfaceAnimationThread (the `android.anim.lf` thread) |
| Shell transitions | Runs on Shell main thread |
| SpringAnimation | Must be called on a Looper thread |

Attempting to start an animator from a non-Looper thread throws:
```
AndroidRuntimeException: Animators may only be run on Looper threads
```

### Memory and Resource Considerations

Animation objects can hold references that prevent garbage collection:

1. **AnimatorListener references**: Listeners hold strong references to
   their enclosing class.  Use `AnimatorListenerAdapter` (which has empty
   default implementations) to avoid requiring all callback methods.

2. **AnimationHandler leaks**: Running animators hold strong references
   through AnimationHandler.  Always cancel animations in `onDestroy()`
   or `onDetachedFromWindow()`.

3. **Transition memory**: The Transition Framework captures view state
   (including potentially large bitmaps for shared elements).  These are
   released when the transition completes.

4. **Surface leash cleanup**: In the WM, animation leashes are surfaces
   that consume compositor memory.  The `SurfaceAnimator.reset()` method
   releases the leash when animation completes.

### Animation Testing

The animation system provides several testing hooks:

```java
// Speed up all animations for faster test execution
ValueAnimator.setDurationScale(0f);  // Instant completion

// Use custom AnimationHandler for deterministic timing.
// MyTestFrameCallbackProvider is your own implementation of the
// AnimationHandler.AnimationFrameCallbackProvider interface, which
// captures each posted Choreographer.VsyncCallback instead of
// forwarding it to the real Choreographer.
AnimationHandler testHandler = new AnimationHandler();
testHandler.setProvider(new MyTestFrameCallbackProvider());
AnimationHandler.setTestHandler(testHandler);

// Advance animations by invoking the captured vsync callback with
// FrameData (AnimationHandler.doAnimationFrame() is private,
// so frames can only be driven through the provider):
capturedVsyncCallback.onVsync(new Choreographer.FrameData(targetTimeNanos));
```

For Espresso UI tests:
```java
// In test setup
@Before
public void disableAnimations() {
    // These need ADB shell permissions in a real test
    Settings.Global.putFloat(resolver, Settings.Global.WINDOW_ANIMATION_SCALE, 0f);
    Settings.Global.putFloat(resolver, Settings.Global.TRANSITION_ANIMATION_SCALE, 0f);
    Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f);
}
```

### Common Animation Pitfalls

1. **Starting animations in onResume()**: This can cause flickering because
   the view hierarchy may not be fully laid out.  Use `view.post()` or
   `ViewTreeObserver.OnPreDrawListener` instead.

2. **Not canceling on config change**: Animations that hold view references will
crash after rotation if not canceled in `onPause()` or similar.

3. **Over-animating**: Running many simultaneous animators (>20) can cause
   frame drops even on modern devices.  Batch properties with
   `ViewPropertyAnimator` or `AnimatorSet`.

4. **Animating layout properties**: Animating `width`/`height` triggers
   `requestLayout()` every frame, which is expensive.  Prefer `scaleX`/
   `scaleY` or `setClipBounds()`.

5. **Wrong interpolator**: Using `LinearInterpolator` for UI motion looks
   robotic.  Use `FastOutSlowInInterpolator` (Material Design default) for
   most UI animations.

6. **Ignoring duration scale**: Hard-coded delays that do not respect
   `sDurationScale` will appear too long when animations are sped up
   and too short when slowed down.

### Key Source File Cross-Reference

| Section | Primary Source Files |
|---|---|
| 14.2 View Animation | `frameworks/base/core/java/android/view/animation/Animation.java` |
| | `frameworks/base/core/java/android/view/animation/AnimationSet.java` |
| | `frameworks/base/core/java/android/view/animation/PathInterpolator.java` |
| 14.3 Property Animation | `frameworks/base/core/java/android/animation/ValueAnimator.java` |
| | `frameworks/base/core/java/android/animation/ObjectAnimator.java` |
| | `frameworks/base/core/java/android/animation/AnimatorSet.java` |
| | `frameworks/base/core/java/android/animation/PropertyValuesHolder.java` |
| | `frameworks/base/core/java/android/animation/AnimationHandler.java` |
| 14.4 Transition Framework | `frameworks/base/core/java/android/transition/Transition.java` |
| | `frameworks/base/core/java/android/transition/TransitionManager.java` |
| | `frameworks/base/core/java/android/transition/ChangeBounds.java` |
| | `frameworks/base/core/java/android/transition/Fade.java` |
| 14.6 WM Animations | `frameworks/base/services/core/java/com/android/server/wm/SurfaceAnimator.java` |
| | `frameworks/base/services/core/java/com/android/server/wm/SurfaceAnimationRunner.java` |
| | `frameworks/base/services/core/java/com/android/server/wm/WindowAnimator.java` |
| 14.7 Shell Transitions | `frameworks/base/libs/WindowManager/Shell/src/.../transition/Transitions.java` |
| | `frameworks/base/libs/WindowManager/Shell/src/.../transition/DefaultTransitionHandler.java` |
| 14.7.12 Shared-Surface Transitions | `frameworks/base/core/java/android/window/sharedsurface/SharedAnimationController.java` |
| | `frameworks/base/services/core/java/com/android/server/wm/SharedSurfaceAnimationManager.java` |
| | `frameworks/base/libs/WindowManager/Shell/src/.../sharedsurface/SharedSurfaceTransitionHandler.java` |
| 14.8 Predictive Back | `frameworks/base/libs/WindowManager/Shell/src/.../back/BackAnimationController.java` |
| 14.9 Physics Animation | `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/SpringAnimation.java` |
| | `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/SpringForce.java` |
| | `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/DynamicAnimation.java` |
| 14.10 HWUI Animation | `frameworks/base/libs/hwui/Animator.cpp` |
| | `frameworks/base/libs/hwui/AnimatorManager.cpp` |
| 14.11 Drawable Animation | `frameworks/base/graphics/java/android/graphics/drawable/AnimatedVectorDrawable.java` |
| | `frameworks/base/graphics/java/android/graphics/drawable/AnimatedImageDrawable.java` |
| 14.12 Choreographer | `frameworks/base/core/java/android/view/Choreographer.java` |
| 14.14 Adaptive Refresh Rate | `frameworks/base/core/java/android/view/FrameRateVelocityPoint.java` |
| 14.15 Runtime Motion Tuning | `frameworks/libs/systemui/tunable/src/main/kotlin/TunableValue.kt` |
| | `frameworks/libs/systemui/tunable/src/main/kotlin/impl/SettingsRepository.kt` |
| | `frameworks/libs/systemui/tunable/tools/definitions_generator.py` |

### Glossary of Animation Terms

| Term | Definition |
|---|---|
| **Animator** | Abstract base class for all property animations |
| **Animation** | Abstract base class for view animations (legacy) |
| **AnimationHandler** | Per-thread manager for animation frame callbacks |
| **AnimatorSet** | Orchestrates multiple animators with timing dependencies |
| **Choreographer** | VSYNC-driven callback dispatcher for frame-synchronized work |
| **DynamicAnimation** | Base class for physics-based animations |
| **Evaluator** | Computes intermediate values between keyframes |
| **Fraction** | Progress through an animation cycle, 0.0 to 1.0 |
| **Interpolator** | Maps linear time fraction to non-linear fraction |
| **Keyframe** | A value at a specific fraction of the animation |
| **Leash** | Temporary SurfaceControl parent used during WM animations |
| **PathMotion** | Defines the motion path for position animations |
| **Propagation** | Controls staggered start delays in transitions |
| **PropertyValuesHolder** | Binds a property name to its keyframes and evaluator |
| **RenderNode** | Native drawing container with animatable properties |
| **Scene** | Snapshot of a view hierarchy for transitions |
| **SpringForce** | Damped harmonic oscillator physics model |
| **Staging** | HWUI pattern for transferring state from UI to RenderThread |
| **SurfaceControl** | Handle to a compositor surface in SurfaceFlinger |
| **Transaction** | Atomic batch of SurfaceControl operations |
| **Transformation** | Matrix + alpha result of a view animation |
| **Transition** | Detects and animates property changes between scenes |
| **TransitionInfo** | Describes participating windows in a shell transition |
| **VSYNC** | Vertical synchronization signal from the display |

### Performance Metrics

Key metrics for animation performance evaluation:

| Metric | Target | Source |
|---|---|---|
| Frame duration | < 16.67ms (60Hz) / < 8.33ms (120Hz) | Perfetto `Choreographer#doFrame` |
| Animation callback time | < 2ms | Perfetto `CALLBACK_ANIMATION` |
| Jank rate | < 1% of frames | JankTracker / FrameMetrics |
| Surface frame latency | < 2 VSYNC periods | SurfaceFlinger stats |
| Animation start latency | < 1 frame | Time from start() to first visible frame |
| Transition duration | 150-500ms (typical) | TransitionMetrics |
| Spring settle time | < 500ms | SpringForce threshold crossing |

### Further Reading

For deeper exploration of animation internals, examine these additional
source files:

- `frameworks/base/core/java/android/view/ViewPropertyAnimator.java` -- The
  concise view animation API
- `frameworks/base/graphics/java/android/graphics/animation/RenderNodeAnimator.java`
  -- JNI bridge to HWUI animations (the `android.view.RenderNodeAnimator` class
  is now a thin compatibility subclass of this)
- `frameworks/base/libs/hwui/Interpolator.h` -- Native interpolator
  declarations
- `frameworks/base/libs/hwui/PropertyValuesAnimatorSet.cpp` -- Native
  AnimatorSet for AVD
- `frameworks/base/core/java/android/widget/Scroller.java` -- Fling
  physics for scrolling
- `frameworks/base/core/java/android/widget/OverScroller.java` -- Overscroll
  with elastic edge effects
- `frameworks/base/services/core/java/com/android/server/wm/Transition.java` --
  WM server-side transition state machine
- `frameworks/base/services/core/java/com/android/server/wm/TransitionController.java` --
  WM transition lifecycle manager
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/TransitionAnimationHelper.java` --
  Animation resource loading
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultSurfaceAnimator.java` --
  Surface animation builder
- `frameworks/base/core/java/android/app/ActivityTransitionCoordinator.java` --
  Cross-activity shared element coordination
- `frameworks/base/core/java/android/app/ActivityOptions.java` --
  Activity launch animation options
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/back/CrossActivityBackAnimation.kt` --
  Predictive back cross-activity animation
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/back/CrossTaskBackAnimation.java` --
  Predictive back cross-task animation
- `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/FlingAnimation.java` --
  Fling physics implementation
- `frameworks/base/core/java/com/android/internal/dynamicanimation/animation/Force.java` --
  Force interface for custom physics
- `frameworks/base/core/java/android/animation/Keyframe.java` --
  Time/value pair for keyframe animations
- `frameworks/base/core/java/android/animation/KeyframeSet.java` --
  Ordered collection of keyframes with interpolation
- `frameworks/base/core/java/android/transition/Visibility.java` --
  Base class for appear/disappear transitions
- `frameworks/base/core/java/android/transition/TransitionSet.java` --
  Container for ordered transition groups
- `frameworks/base/core/java/android/transition/Scene.java` --
  View hierarchy snapshot for transitions
- `frameworks/base/core/java/android/view/animation/Transformation.java` --
  Matrix + alpha transform result
- `frameworks/base/core/java/android/view/animation/AnimationUtils.java` --
  Animation loading and timing utilities
- `frameworks/base/services/core/java/com/android/server/wm/WindowAnimationSpec.java` --
  Wraps view Animation for SurfaceControl
- `frameworks/base/services/core/java/com/android/server/wm/LocalAnimationAdapter.java` --
  Adapter for WM-local animations
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/MixedTransitionHandler.java` --
  Handles overlapping transitions
- `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/RemoteTransitionHandler.java` --
  Delegates transitions to external apps

### Relationship to Other Chapters

This chapter connects to several other topics covered in this book:

- **Chapter 13 (Graphics Render Pipeline)**: HWUI animations run on the
  RenderThread described in the graphics chapter.  Understanding display
  lists, RenderNodes, and the GPU pipeline is essential for understanding
  why RenderThread animations are jank-free.

- **Chapter 9 (Binder IPC)**: Shell transitions use Binder to communicate
  between the system_server (WindowManager) and the Shell process.  The
  `ITransitionPlayer` interface is a Binder interface, and `TransitionInfo`
  is a Parcelable transferred across the process boundary.

- **Chapter 4 (Boot and Init)**: The animation system is initialized during
  system server startup.  The `WindowManagerService` creates the
  `WindowAnimator`, `SurfaceAnimationRunner`, and animation threads during
  boot.

- **Chapter 5 (Kernel)**: VSYNC signals originate from the display hardware
  driver and are delivered through the kernel to userspace via the
  `DisplayEventReceiver` -> `Choreographer` pipeline.

The animation system sits at the intersection of application framework,
system services, and graphics pipeline, making it one of the most
cross-cutting subsystems in AOSP.
