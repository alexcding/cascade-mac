//! Apart from the renderer: `build.rs` writes what is `repr(C)` there into the shaders.

use objc2::runtime::ProtocolObject;
use objc2_metal::MTLTexture;
use std::ptr;

/// The `IOSurface` a layer's texture is in.
#[repr(C)]
struct IOSurface([u8; 0]);

// SAFETY: This is how Objective-C spells a pointer to one.
unsafe impl objc2::RefEncode for IOSurface {
    const ENCODING_REF: objc2::Encoding =
        objc2::Encoding::Pointer(&objc2::Encoding::Struct("__IOSurface", &[]));
}

#[link(name = "IOSurface", kind = "framework")]
unsafe extern "C" {
    fn IOSurfaceSetPurgeable(surface: *mut IOSurface, state: u32, old_state: *mut u32) -> i32;
}

/// Lets macOS take the memory of a layer's texture, or holds it again.
pub(crate) fn set_volatile(texture: &ProtocolObject<dyn MTLTexture>, volatile: bool) {
    // SAFETY: The texture owns the surface it answers with, if it is in one, and outlives the call, which may be given no
    // place for the old state. 0 is `kIOSurfacePurgeableNonVolatile` and 1 `kIOSurfacePurgeableVolatile`.
    unsafe {
        let surface: *mut IOSurface = objc2::msg_send![texture, iosurface];
        if !surface.is_null() {
            IOSurfaceSetPurgeable(surface, volatile.into(), ptr::null_mut());
        }
    }
}
