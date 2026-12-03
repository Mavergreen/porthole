#include <FL/Fl.H>
#include <FL/Fl_Button.H>
#include <FL/Fl_Window.H>
#include <FL/fl_ask.H>
#include <cstring>
#include <cstdio>

static bool loop_ran;
static void choose_stock(void *window) {
    Fl_Window *dialog = Fl::first_window();
    if (dialog && dialog != window) {
        for (int index = 0; index < dialog->children(); ++index) {
            Fl_Button *button = dynamic_cast<Fl_Button *>(dialog->child(index));
            if (button && button->label() && std::strcmp(button->label(), "First") == 0) {
                button->do_callback();
                return;
            }
        }
    }
    Fl::repeat_timeout(0.02, choose_stock, window);
}

static void mark_loop(void *) {
    loop_ran = true;
}

int main(int argc, char **argv) {
    const bool stock = argc > 1 && std::strcmp(argv[1], "stock") == 0;
    Fl_Window owner(200, 100, "FLTK fixture");
    owner.show();
    Fl::add_timeout(0.01, mark_loop);
    if (stock) Fl::add_timeout(0.02, choose_stock, &owner);
    const int chosen = fl_choice("Choose item %d", "Cancel", "First", "Second", 42);
    if (!loop_ran || chosen != (stock ? 1 : 2)) {
        std::fprintf(stderr, "FLTK choice result %d, event loop ran %d\n", chosen, loop_ran);
        return 1;
    }
    if (stock) return 0;
    const char *typed = fl_input("Type %s", "initial", "anything");
    if (!typed || std::strcmp(typed, "Résumé") != 0) return 2;
    if (fl_input("Cancel me", "initial")) return 3;
    return 0;
}
