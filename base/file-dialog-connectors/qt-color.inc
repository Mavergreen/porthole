// QColorDialog's stock controls round to 8 bits. Return the typed 16-bit
// result through the public Qt6 getColor entry point instead.
namespace {

void describeColor(JsonBuilder *builder, const QRgba64 &color, bool alpha)
{
    beginArray(builder, "fields");
    json_builder_begin_object(builder);
    stringMember(builder, "id", QStringLiteral("color"));
    stringMember(builder, "type", QStringLiteral("color"));
    stringMember(builder, "label", QColorDialog::tr("Color"));
    boolMember(builder, "alpha", alpha);
    beginArray(builder, "initial");
    for (int component : {color.red(), color.green(), color.blue(), color.alpha()})
        json_builder_add_int_value(builder, component);
    json_builder_end_array(builder);
    json_builder_end_object(builder);
    json_builder_end_array(builder);
    beginArray(builder, "actions");
    action(builder, QStringLiteral("accept"), QColorDialog::tr("OK"), true, false, true);
    action(builder, QStringLiteral("cancel"), QColorDialog::tr("Cancel"), false, true, true);
    json_builder_end_array(builder);
}

QColor colorResult(JsonObject *response, bool alpha)
{
    if (stringValue(member(response, "action_id")) != QLatin1String("accept"))
        return QColor();
    JsonNode *values = member(response, "values");
    JsonNode *color = values && JSON_NODE_HOLDS_OBJECT(values) ? member(json_node_get_object(values), "color") : nullptr;
    if (!color || !JSON_NODE_HOLDS_ARRAY(color))
        return QColor();
    JsonArray *array = json_node_get_array(color);
    quint16 channels[4];
    if (json_array_get_length(array) != 4)
        return QColor();
    for (unsigned index = 0; index < 4; ++index) {
        JsonNode *channel = json_array_get_element(array, index);
        if (!JSON_NODE_HOLDS_VALUE(channel) || json_node_get_value_type(channel) != G_TYPE_INT64)
            return QColor();
        const gint64 unit = json_node_get_int(channel);
        if (unit < 0 || unit > 65535)
            return QColor();
        channels[index] = static_cast<quint16>(unit);
    }
    if (!alpha && channels[3] != 65535)
        return QColor();
    return QColor::fromRgba64(channels[0], channels[1], channels[2], channels[3]);
}

} // namespace

extern "C" bool porthole_qt6_color(void *storage, const void *initial, void *parent, const void *title, int options)
{
    static_assert(std::is_trivially_copyable<QColor>::value, "Qt6 color result must be trivially copyable");
    static_assert(sizeof(QColor) == 2 * sizeof(quint64), "Qt6 color result must fit two x86_64 registers");
    QApplication *app = qobject_cast<QApplication *>(QCoreApplication::instance());
    const QColor &source = *static_cast<const QColor *>(initial);
    if (!app || app->thread() != QThread::currentThread() || source.spec() != QColor::Rgb ||
        (options != 0 && options != QColorDialog::ShowAlphaChannel))
        return false;
    const bool alpha = options == QColorDialog::ShowAlphaChannel;
    const QRgba64 color = source.rgba64();
    if (!alpha && color.alpha() != 65535)
        return false;

    ScopedDialog<QDialog> owned(static_cast<QWidget *>(parent));
    QDialog *dialog = owned.dialog.data();
    const QString &caption = *static_cast<const QString *>(title);
    dialog->setWindowTitle(caption.isEmpty() ? QColorDialog::tr("Select Color") : caption);
    GObjectPtr<JsonBuilder> builder(json_builder_new(), g_object_unref);
    if (!startRequest(builder.get(), dialog, "color"))
        return false;
    describeColor(builder.get(), color, alpha);
    GObjectPtr<JsonParser> reply(json_parser_new(), g_object_unref);
    const NativeResult outcome = callClient(dialog, requestData(builder.get()), reply.get());
    if (outcome == NativeResult::Unavailable)
        return false;
    QColor chosen;
    if (outcome == NativeResult::Accepted)
        chosen = colorResult(json_node_get_object(json_parser_get_root(reply.get())), alpha);
    std::memcpy(storage, &chosen, sizeof(chosen));
    return true;
}
