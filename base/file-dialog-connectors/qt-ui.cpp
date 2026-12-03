#include <json-glib/json-glib.h>

#include <QAbstractButton>
#include <QAbstractItemModel>
#include <QApplication>
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QEventLoop>
#include <QInputDialog>
#include <QLineEdit>
#include <QMessageBox>
#include <QPointer>
#include <QProcess>
#include <QPushButton>
#include <QTextDocument>
#include <QThread>

#if QT_VERSION >= QT_VERSION_CHECK(6, 8, 0)
#include <QColorDialog>
#include <cstring>
#include <type_traits>
#endif

#include <memory>
#include <new>

namespace {

const char *const inputId = "value";
thread_local QList<const QDialog *> activeDialogs;

class ActiveDialog {
public:
    explicit ActiveDialog(const QDialog *dialog) { activeDialogs.append(dialog); }
    ~ActiveDialog() { activeDialogs.removeLast(); }
};

template <typename T>
using GObjectPtr = std::unique_ptr<T, decltype(&g_object_unref)>;

void stringMember(JsonBuilder *builder, const char *key, const QString &value)
{
    json_builder_set_member_name(builder, key);
    json_builder_add_string_value(builder, value.toUtf8().constData());
}

void integerMember(JsonBuilder *builder, const char *key, int value)
{
    json_builder_set_member_name(builder, key);
    json_builder_add_int_value(builder, value);
}

void boolMember(JsonBuilder *builder, const char *key, bool value)
{
    json_builder_set_member_name(builder, key);
    json_builder_add_boolean_value(builder, value);
}

void beginArray(JsonBuilder *builder, const char *key)
{
    json_builder_set_member_name(builder, key);
    json_builder_begin_array(builder);
}

QString stringValue(JsonNode *node)
{
    if (!node || !JSON_NODE_HOLDS_VALUE(node) || json_node_get_value_type(node) != G_TYPE_STRING)
        return QString();
    return QString::fromUtf8(json_node_get_string(node));
}

JsonNode *member(JsonObject *object, const char *key)
{
    return object && json_object_has_member(object, key) ? json_object_get_member(object, key) : nullptr;
}

bool plain(const QString &text)
{
    return !Qt::mightBeRichText(text);
}

QString buttonTitle(QString title)
{
    // A single ampersand denotes a Qt keyboard mnemonic. A doubled one is
    // literal. Neither the Linux mnemonic nor its marker belongs in AppKit.
    QString result;
    for (int i = 0; i < title.size(); ++i) {
        const QChar character = title.at(i);
        if (character == QLatin1Char('&')) {
            if (i + 1 == title.size())
                continue;
            result += title.at(++i);
        } else {
            result += character;
        }
    }
    return result;
}

void action(JsonBuilder *builder, const QString &id, const QString &title, bool isDefault, bool cancel, bool enabled, bool destructive = false)
{
    json_builder_begin_object(builder);
    stringMember(builder, "id", id);
    stringMember(builder, "label", title);
    boolMember(builder, "default", isDefault && enabled);
    boolMember(builder, "cancel", cancel && enabled);
    boolMember(builder, "enabled", enabled);
    if (destructive)
        boolMember(builder, "destructive", true);
    json_builder_end_object(builder);
}

bool startRequest(JsonBuilder *builder, QDialog *dialog, const char *kind)
{
    if (dialog->windowTitle().isEmpty() || dialog->isVisible() || dialog->testAttribute(Qt::WA_DeleteOnClose))
        return false;
    json_builder_begin_object(builder);
    stringMember(builder, "kind", QString::fromLatin1(kind));
    stringMember(builder, "title", dialog->windowTitle());
    QWidget *parent = dialog->parentWidget();
    if (!parent || dialog->windowModality() != Qt::WindowModal) {
        stringMember(builder, "scope", QString::fromLatin1("application"));
        return true;
    }
#if QT_VERSION >= QT_VERSION_CHECK(5, 0, 0)
    if (QApplication::platformName() != QLatin1String("xcb"))
        return false;
#endif
    const WId id = parent->window()->effectiveWinId();
    if (!id)
        return false;
    stringMember(builder, "scope", QString::fromLatin1("window"));
    stringMember(builder, "owner", QString::fromLatin1("x11:") + QString::number(id, 16));
    return true;
}

bool describeAlert(JsonBuilder *builder, QMessageBox *box)
{
    if (!box->detailedText().isEmpty() || box->textFormat() == Qt::RichText ||
        (box->textFormat() == Qt::AutoText && !plain(box->text())) || !plain(box->informativeText()))
        return false;
#if QT_VERSION >= QT_VERSION_CHECK(5, 2, 0)
    if (box->checkBox())
        return false;
#endif
    if (box->escapeButton() && box->escapeButton() != box->button(QMessageBox::Cancel))
        return false;
    QString message = box->text();
    if (!box->informativeText().isEmpty())
        message += QString::fromLatin1("\n\n") + box->informativeText();
    stringMember(builder, "message", message);
    beginArray(builder, "fields");
    json_builder_end_array(builder);
    beginArray(builder, "actions");
    const QList<QAbstractButton *> buttons = box->buttons();
    if (buttons.isEmpty())
        return false;
    for (QAbstractButton *button : buttons) {
        const QMessageBox::StandardButton id = box->standardButton(button);
        const QPushButton *push = qobject_cast<QPushButton *>(button);
        if (id == QMessageBox::NoButton || !push || push->menu())
            return false;
        const QString title = buttonTitle(button->text());
        if (title.trimmed().isEmpty())
            return false;
        const bool cancel = id == QMessageBox::Cancel;
        action(builder, QString::number(id), title, button == box->defaultButton(), cancel, button->isEnabled(),
               box->buttonRole(button) == QMessageBox::DestructiveRole);
    }
    json_builder_end_array(builder);
    return true;
}

QStringList inputChoices(QInputDialog *input)
{
    return input->inputMode() == QInputDialog::TextInput ? input->comboBoxItems() : QStringList();
}

bool describeInput(JsonBuilder *builder, QInputDialog *input)
{
    if (input->inputMode() == QInputDialog::DoubleInput || input->testOption(QInputDialog::NoButtons) ||
        input->testOption(QInputDialog::UseListViewForComboBoxItems) ||
        !plain(input->labelText()) || input->labelText().trimmed().isEmpty())
        return false;
#if QT_VERSION >= QT_VERSION_CHECK(5, 2, 0)
    if (input->testOption(QInputDialog::UsePlainTextEditForTextInput))
        return false;
#endif
    const QStringList choices = inputChoices(input);
    if (input->inputMode() == QInputDialog::TextInput && input->textEchoMode() != QLineEdit::Normal)
        return false;
    if ((!choices.isEmpty() && input->isComboBoxEditable()) ||
        (input->inputMode() == QInputDialog::IntInput && input->intStep() != 1))
        return false;
    for (QLineEdit *edit : input->findChildren<QLineEdit *>()) {
        if ((edit->validator() || !edit->inputMask().isEmpty() || edit->maxLength() != 32767) &&
            input->inputMode() == QInputDialog::TextInput)
            return false;
    }
    const QDialogButtonBox *buttons = input->findChild<QDialogButtonBox *>();
    if (!buttons || !buttons->button(QDialogButtonBox::Ok) || !buttons->button(QDialogButtonBox::Cancel))
        return false;
    const QString okTitle = buttonTitle(input->okButtonText());
    const QString cancelTitle = buttonTitle(input->cancelButtonText());
    if (okTitle.trimmed().isEmpty() || cancelTitle.trimmed().isEmpty())
        return false;

    beginArray(builder, "fields");
    json_builder_begin_object(builder);
    stringMember(builder, "id", QString::fromLatin1(inputId));
    stringMember(builder, "label", input->labelText());
    if (input->inputMode() == QInputDialog::IntInput) {
        stringMember(builder, "type", QString::fromLatin1("integer"));
        integerMember(builder, "initial", input->intValue());
        integerMember(builder, "min", input->intMinimum());
        integerMember(builder, "max", input->intMaximum());
    } else if (choices.isEmpty()) {
        stringMember(builder, "type", QString::fromLatin1("text"));
        stringMember(builder, "initial", input->textValue());
    } else {
        const QComboBox *combo = input->findChild<QComboBox *>();
        const int currentChoice = combo ? combo->currentIndex() : -1;
        if (currentChoice < 0 || currentChoice >= choices.size())
            return false;
        stringMember(builder, "type", QString::fromLatin1("choice"));
        stringMember(builder, "initial", QString::number(currentChoice));
        beginArray(builder, "options");
        for (int index = 0; index < choices.size(); ++index) {
            if (choices.at(index).trimmed().isEmpty())
                return false;
            json_builder_begin_object(builder);
            stringMember(builder, "id", QString::number(index));
            stringMember(builder, "label", choices.at(index));
            const QModelIndex item = combo->model()->index(index, combo->modelColumn(), combo->rootModelIndex());
            boolMember(builder, "enabled", combo->model()->flags(item).testFlag(Qt::ItemIsEnabled));
            json_builder_end_object(builder);
        }
        json_builder_end_array(builder);
    }
    json_builder_end_object(builder);
    json_builder_end_array(builder);
    beginArray(builder, "actions");
    action(builder, QString::fromLatin1("accept"), okTitle, true, false, buttons->button(QDialogButtonBox::Ok)->isEnabled());
    action(builder, QString::fromLatin1("cancel"), cancelTitle, false, true, buttons->button(QDialogButtonBox::Cancel)->isEnabled());
    json_builder_end_array(builder);
    return true;
}

enum class NativeResult { Unavailable, Cancelled, Accepted, DialogFinished };

NativeResult callClient(QDialog *dialog, const QByteArray &request, JsonParser *reply)
{
    QString program = QString::fromLocal8Bit(qgetenv("PORTHOLE_FILE_DIALOG_CLIENT"));
    if (program.isEmpty())
        program = QString::fromLatin1("/usr/local/bin/porthole-file-dialog");
    QProcess process;
    process.start(program, QStringList() << QString::fromLatin1("--native-ui"));
    if (!process.waitForStarted(2000)) {
        return process.error() == QProcess::FailedToStart ? NativeResult::Unavailable : NativeResult::Cancelled;
    }

    QEventLoop loop;
    QPointer<QDialog> guard(dialog);
    QObject::connect(dialog, SIGNAL(finished(int)), &loop, SLOT(quit()));
    QObject::connect(dialog, SIGNAL(destroyed(QObject*)), &loop, SLOT(quit()));
    QObject::connect(&process, SIGNAL(finished(int,QProcess::ExitStatus)), &loop, SLOT(quit()));
    process.write(request);
    process.closeWriteChannel();
    if (process.state() != QProcess::NotRunning)
        loop.exec(QEventLoop::DialogExec);
    if (!guard || process.state() != QProcess::NotRunning) {
        process.kill();
        process.waitForFinished(1000);
        return NativeResult::DialogFinished;
    }
    if (process.exitStatus() != QProcess::NormalExit || process.exitCode() != 0)
        return NativeResult::Cancelled;
    const QByteArray answer = process.readAllStandardOutput();
    if (!json_parser_load_from_data(reply, answer.constData(), answer.size(), nullptr))
        return NativeResult::Cancelled;
    JsonNode *root = json_parser_get_root(reply);
    if (!root || !JSON_NODE_HOLDS_OBJECT(root))
        return NativeResult::Cancelled;
    const QString outcome = stringValue(member(json_node_get_object(root), "outcome"));
    if (outcome == QLatin1String("unavailable"))
        return NativeResult::Unavailable;
    return outcome == QLatin1String("accepted") ? NativeResult::Accepted : NativeResult::Cancelled;
}

QAbstractButton *findAction(QMessageBox *box, const QString &id)
{
    for (QAbstractButton *button : box->buttons()) {
        if (QString::number(box->standardButton(button)) == id)
            return button;
    }
    return nullptr;
}

int finishAlert(QMessageBox *box, JsonObject *response)
{
    QAbstractButton *button = findAction(box, stringValue(member(response, "action_id")));
    if (!button || !button->isEnabled())
        button = box->button(QMessageBox::Cancel);
    if (!button || !button->isEnabled()) {
        box->reject();
        return QDialog::Rejected;
    }
    const int result = box->standardButton(button);
    button->click();
    return result;
}

bool applyInput(QInputDialog *input, JsonObject *response)
{
    const QDialogButtonBox *buttons = input->findChild<QDialogButtonBox *>();
    if (stringValue(member(response, "action_id")) != QLatin1String("accept") ||
        !buttons || !buttons->button(QDialogButtonBox::Ok) || !buttons->button(QDialogButtonBox::Ok)->isEnabled())
        return false;
    JsonNode *values = member(response, "values");
    if (!values || !JSON_NODE_HOLDS_OBJECT(values))
        return false;
    JsonNode *value = member(json_node_get_object(values), inputId);
    if (!value || !JSON_NODE_HOLDS_VALUE(value))
        return false;
    if (input->inputMode() == QInputDialog::IntInput) {
        if (json_node_get_value_type(value) != G_TYPE_INT64)
            return false;
        const gint64 integer = json_node_get_int(value);
        if (integer < input->intMinimum() || integer > input->intMaximum())
            return false;
        input->setIntValue(static_cast<int>(integer));
    } else {
        QString text = stringValue(value);
        if (text.isNull())
            return false;
        const QStringList choices = inputChoices(input);
        if (!choices.isEmpty()) {
            bool valid = false;
            const int index = text.toInt(&valid);
            if (!valid || index < 0 || index >= choices.size() || text != QString::number(index))
                return false;
            QComboBox *combo = input->findChild<QComboBox *>();
            if (!combo)
                return false;
            const QModelIndex item = combo->model()->index(index, combo->modelColumn(), combo->rootModelIndex());
            if (!combo->model()->flags(item).testFlag(Qt::ItemIsEnabled))
                return false;
            combo->setCurrentIndex(index);
            return true;
        }
        input->setTextValue(text);
    }
    return true;
}

QByteArray requestData(JsonBuilder *builder)
{
    json_builder_end_object(builder);
    std::unique_ptr<JsonNode, decltype(&json_node_free)> request(json_builder_get_root(builder), json_node_free);
    GObjectPtr<JsonGenerator> generator(json_generator_new(), g_object_unref);
    json_generator_set_root(generator.get(), request.get());
    std::unique_ptr<gchar, decltype(&g_free)> data(json_generator_to_data(generator.get(), nullptr), g_free);
    return QByteArray(data.get());
}

} // namespace

extern "C" bool porthole_qt_ui_dialog_exec(void *object, int *result)
{
    QDialog *dialog = static_cast<QDialog *>(object);
    if (!dialog || !QApplication::instance() || dialog->thread() != QThread::currentThread())
        return false;
    const QMetaObject *type = dialog->metaObject();
    const bool isAlert = type == &QMessageBox::staticMetaObject;
    const bool isInput = type == &QInputDialog::staticMetaObject;
    if (!isAlert && !isInput)
        return false;
    if (activeDialogs.contains(dialog)) {
        *result = -1;
        return true;
    }

    GObjectPtr<JsonBuilder> builder(json_builder_new(), g_object_unref);
    if (!startRequest(builder.get(), dialog, isAlert ? "alert" : "form"))
        return false;
    if (!(isAlert ? describeAlert(builder.get(), static_cast<QMessageBox *>(dialog))
                  : describeInput(builder.get(), static_cast<QInputDialog *>(dialog))))
        return false;
    ActiveDialog activity(dialog);
    QPointer<QDialog> guard(dialog);
    GObjectPtr<JsonParser> reply(json_parser_new(), g_object_unref);
    const NativeResult outcome = callClient(dialog, requestData(builder.get()), reply.get());
    if (outcome == NativeResult::Unavailable)
        return false;
    if (!guard || outcome == NativeResult::DialogFinished) {
        *result = guard ? guard->result() : QDialog::Rejected;
        return true;
    }
    JsonObject *response = outcome == NativeResult::Accepted ? json_node_get_object(json_parser_get_root(reply.get())) : nullptr;
    if (isAlert) {
        *result = finishAlert(static_cast<QMessageBox *>(dialog), response);
    } else {
        QInputDialog *input = static_cast<QInputDialog *>(dialog);
        const bool accepted = applyInput(input, response);
        if (guard)
            input->done(accepted ? QDialog::Accepted : QDialog::Rejected);
        *result = accepted ? QDialog::Accepted : QDialog::Rejected;
    }
    return true;
}

namespace {

template <typename Dialog>
struct ScopedDialog {
    explicit ScopedDialog(QWidget *parent) : dialog(new Dialog(parent)) {}
    ~ScopedDialog() { delete dialog.data(); }
    QPointer<Dialog> dialog;
};

void setupInput(QInputDialog *input, const void *title, const void *label)
{
    input->setWindowTitle(*static_cast<const QString *>(title));
    input->setLabelText(*static_cast<const QString *>(label));
}

bool finishStaticText(void *destination, QPointer<QInputDialog> input, const QString &initial, bool *ok)
{
    int result;
    if (!porthole_qt_ui_dialog_exec(input.data(), &result))
        return false;
    const bool accepted = result == QDialog::Accepted && input;
    new (destination) QString(accepted ? input->textValue() : initial);
    if (ok)
        *ok = accepted;
    return true;
}

} // namespace

extern "C" bool porthole_qt_ui_message_box(void *parent, const void *title, const void *message,
                                         int buttons, int defaultButton, int icon, int *result)
{
    // Qt interprets a default button outside the provided flags as its older
    // Qt 4.0 button calling convention. Preserve the original overload there.
    if (!buttons || (defaultButton && !(buttons & defaultButton)) ||
        !qobject_cast<QApplication *>(QCoreApplication::instance()))
        return false;
    ScopedDialog<QMessageBox> owned(static_cast<QWidget *>(parent));
    QMessageBox *box = owned.dialog.data();
    box->setIcon(static_cast<QMessageBox::Icon>(icon));
    box->setWindowTitle(*static_cast<const QString *>(title));
    box->setText(*static_cast<const QString *>(message));
    box->setStandardButtons(QMessageBox::StandardButtons(static_cast<QMessageBox::StandardButton>(buttons)));
    if (defaultButton) {
        box->setDefaultButton(static_cast<QMessageBox::StandardButton>(defaultButton));
    } else {
        for (int flag = QMessageBox::FirstButton; flag <= QMessageBox::LastButton; flag <<= 1) {
            const QMessageBox::StandardButton standard = static_cast<QMessageBox::StandardButton>(flag);
            QAbstractButton *button = box->button(standard);
            if (button && box->buttonRole(button) == QMessageBox::AcceptRole) {
                box->setDefaultButton(standard);
                break;
            }
        }
    }
    if (!porthole_qt_ui_dialog_exec(box, result))
        return false;
    if (*result == QDialog::Rejected)
        *result = QMessageBox::Cancel;
    return true;
}

extern "C" bool porthole_qt_ui_input_text(void *destination, void *parent, const void *title,
                                        const void *label, int echo, const void *text,
                                        bool *ok, int flags, int hints)
{
    if (flags || hints || echo != QLineEdit::Normal ||
        !qobject_cast<QApplication *>(QCoreApplication::instance()))
        return false;
    ScopedDialog<QInputDialog> owned(static_cast<QWidget *>(parent));
    QInputDialog *input = owned.dialog.data();
    setupInput(input, title, label);
    const QString initial = *static_cast<const QString *>(text);
    input->setTextValue(initial);
    return finishStaticText(destination, owned.dialog, QString(), ok);
}

extern "C" bool porthole_qt_ui_input_item(void *destination, void *parent, const void *title,
                                        const void *label, const void *items, int index,
                                        bool editable, bool *ok, int flags, int hints)
{
    if (flags || hints || editable || !qobject_cast<QApplication *>(QCoreApplication::instance()))
        return false;
    const QStringList &choices = *static_cast<const QStringList *>(items);
    if (index < 0 || index >= choices.size())
        return false;
    ScopedDialog<QInputDialog> owned(static_cast<QWidget *>(parent));
    QInputDialog *input = owned.dialog.data();
    setupInput(input, title, label);
    input->setComboBoxItems(choices);
    const QString initial = choices.at(index);
    input->setTextValue(initial);
    return finishStaticText(destination, owned.dialog, initial, ok);
}

extern "C" bool porthole_qt_ui_input_int(void *parent, const void *title, const void *label,
                                       int value, int minimum, int maximum, int step,
                                       bool *ok, int flags, int *result)
{
    if (flags || step != 1 || minimum > maximum || !qobject_cast<QApplication *>(QCoreApplication::instance()))
        return false;
    ScopedDialog<QInputDialog> owned(static_cast<QWidget *>(parent));
    QInputDialog *input = owned.dialog.data();
    setupInput(input, title, label);
    input->setInputMode(QInputDialog::IntInput);
    input->setIntRange(minimum, maximum);
    input->setIntValue(value);
    int status;
    if (!porthole_qt_ui_dialog_exec(input, &status))
        return false;
    const bool accepted = status == QDialog::Accepted && owned.dialog;
    *result = accepted ? input->intValue() : value;
    if (ok)
        *ok = accepted;
    return true;
}

#if QT_VERSION >= QT_VERSION_CHECK(6, 8, 0) && QT_VERSION < QT_VERSION_CHECK(7, 0, 0)
#include "qt-color.inc"
#endif
