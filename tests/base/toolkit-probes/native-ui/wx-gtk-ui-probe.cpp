#include <wx/app.h>
#include <wx/choicdlg.h>
#include <wx/frame.h>
#include <wx/msgdlg.h>
#include <wx/timer.h>

#include <cstdlib>
#include <cstring>

wxIMPLEMENT_APP_NO_MAIN(wxApp);

int main(int argc, char **argv)
{
    if (argc != 2)
        return 10;
    const bool choice = std::strcmp(argv[1], "wx-choice") == 0;
argc = 1;
argv[1] = nullptr;
    if (!wxEntryStart(argc, argv) || !wxTheApp->CallOnInit())
        return 11;
    auto *parent = new wxFrame(nullptr, wxID_ANY, "Porthole wxGTK probe");
    parent->Show();
    wxTheApp->Yield();

    int result = 1;
    if (choice) {
        const wxString labels[] = {"PDF", "PDF"};
        wxSingleChoiceDialog dialog(parent, "Pick an output", "Export", 2, labels);
        wxTimer dismiss(&dialog);
        dialog.Bind(wxEVT_TIMER, [&dialog](wxTimerEvent &) {
            if (!dialog.IsShown())
                std::abort();
            dialog.SetSelection(1);
            dialog.EndModal(wxID_OK);
        });
        dismiss.StartOnce(100);
        result = dialog.ShowModal() == wxID_OK && dialog.GetSelection() == 1 ? 0 : 2;
    } else {
        wxMessageDialog dialog(parent, "Export this item?", "Export", wxOK | wxCANCEL);
        dialog.SetOKCancelLabels("&Export", "&Cancel");
        result = dialog.ShowModal() == wxID_OK ? 0 : 3;
    }
    parent->Destroy();
    wxTheApp->OnExit();
    wxEntryCleanup();
    return result;
}
