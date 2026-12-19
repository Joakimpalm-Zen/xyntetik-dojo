"""Resize the window under a point in the private Xvfb screen, without a window manager."""
import ctypes as c


def resize(hands, width, height):
    x, display = hands.x11, hands.display
    x.XDefaultRootWindow.argtypes = [c.c_void_p]
    x.XDefaultRootWindow.restype = c.c_ulong
    root = x.XDefaultRootWindow(display)
    x.XTranslateCoordinates.argtypes = [c.c_void_p, c.c_ulong, c.c_ulong, c.c_int, c.c_int,
                                        c.POINTER(c.c_int), c.POINTER(c.c_int), c.POINTER(c.c_ulong)]
    child, left, top = c.c_ulong(), c.c_int(), c.c_int()
    x.XTranslateCoordinates(display, root, root, 80, 80, c.byref(left), c.byref(top), c.byref(child))
    if not child.value:
        raise RuntimeError("no main window at the corner of the private screen")
    x.XResizeWindow.argtypes = [c.c_void_p, c.c_ulong, c.c_uint, c.c_uint]
    x.XResizeWindow(display, child, width, height)
    x.XFlush(display)
