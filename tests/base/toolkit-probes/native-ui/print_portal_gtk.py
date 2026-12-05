#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Let the real GTK print-document renderer consume the selected range."""

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

operation = Gtk.PrintOperation()
operation.set_n_pages(2)
drawn = []


def draw(_operation, context, page):
    drawn.append(page)
    cairo = context.get_cairo_context()
    cairo.rectangle(20 + page * 20, 20, 20, 20)
    cairo.fill()


operation.connect("draw-page", draw)
result = operation.run(Gtk.PrintOperationAction.PRINT_DIALOG, None)
assert result == Gtk.PrintOperationResult.APPLY, result
assert drawn == [1], drawn
