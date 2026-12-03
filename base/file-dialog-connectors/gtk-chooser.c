/* Standard GTK FileChooserDialog API adapter. GTK is resolved at runtime;
 * no GTK major is loaded into applications that use another toolkit.
 * g_module_symbol coverage includes GI callers resolving explicit libraries. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gio/gio.h>
#include <gmodule.h>
#include <json-glib/json-glib.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <link.h>
#include <stdarg.h>

static GModule *gtk_module;
typedef struct { const char *name; gpointer result; } GtkSymbol;
static int loaded_gtk(struct dl_phdr_info *info,size_t size,void *data) {
    (void)size;GtkSymbol *symbol=data;
    const char *base=strrchr(info->dlpi_name,'/');base=base?base+1:info->dlpi_name;
    if(!g_str_has_prefix(base,"libgtk-")&&!g_str_has_prefix(base,"libgdk-"))return 0;
    void *handle=dlopen(info->dlpi_name,RTLD_LAZY|RTLD_NOLOAD);if(!handle)return 0;
    symbol->result=dlsym(handle,symbol->name);dlclose(handle);return symbol->result!=NULL;
}
static gpointer lookup(const char *name) {
    gpointer result=dlsym(RTLD_NEXT,name);
    if (!result && gtk_module) {
        gboolean (*symbol)(GModule *,const gchar *,gpointer *)=dlsym(RTLD_NEXT,"g_module_symbol");
        if (symbol) symbol(gtk_module,name,&result);
    }
    if(!result){GtkSymbol symbol={name,NULL};dl_iterate_phdr(loaded_gtk,&symbol);result=symbol.result;}
    return result;
}
static gboolean legacy_chooser(gpointer widget) {
    GType type=g_type_from_name("GtkFileSelection");
    return type && widget && G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,type);
}
static gboolean chooser(gpointer widget) {
    GType type=g_type_from_name("GtkFileChooserDialog");
    return (type && widget && G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,type)) || legacy_chooser(widget);
}
static guint major(void) {
    guint (*version)(void)=lookup("gtk_get_major_version");
    if(version)return version();
    const guint *value=lookup("gtk_major_version");return value?*value:0;
}
typedef struct {GMainLoop *loop;guint64 generation;int response;} Run;
typedef struct {
    GPtrArray *files;
    GSubprocess *process;
    Run *run;
    guint64 generation;
    gboolean running,accepted,destroyed,released_gdk;
    int response;
} Selection;
static void selection_free(gpointer data) {
    Selection *state=data;
    if (state->process) { g_subprocess_force_exit(state->process); g_object_unref(state->process); }
    if (state->files) g_ptr_array_unref(state->files);
    g_free(state);
}
static GQuark selection_key(void) { return g_quark_from_static_string("porthole-file-chooser-selection-v1"); }
static Selection *selection(gpointer widget) { return G_IS_OBJECT(widget)?g_object_get_qdata(widget,selection_key()):NULL; }
static void member_string(JsonBuilder *b,const char *key,const char *value) {
    if (!value || !g_utf8_validate(value,-1,NULL)) return;
    json_builder_set_member_name(b,key);json_builder_add_string_value(b,value);
}
static void member_bool(JsonBuilder *b,const char *key,gboolean value) {
    json_builder_set_member_name(b,key);json_builder_add_boolean_value(b,value);
}
/* GTK2 predates filter serialization. Capture its public rule setters;
 * custom callbacks remain application validation, not invented native rules. */
typedef struct { guint kind;gchar *pattern; } FilterRule;
static void filter_rule_free(gpointer data){FilterRule *rule=data;g_free(rule->pattern);g_free(rule);}
static GQuark filter_rules_key(void){return g_quark_from_static_string("porthole-gtk-filter-rules-v1");}
static void remember_rule(gpointer filter,guint kind,const char *pattern) {
    if(!G_IS_OBJECT(filter)||!pattern)return;
    GPtrArray *rules=g_object_get_qdata(filter,filter_rules_key());
    if(!rules){rules=g_ptr_array_new_with_free_func(filter_rule_free);g_object_set_qdata_full(filter,filter_rules_key(),rules,(GDestroyNotify)g_ptr_array_unref);}
    if(rules->len>=128)return;
    FilterRule *rule=g_new0(FilterRule,1);rule->kind=kind;rule->pattern=g_strdup(pattern);g_ptr_array_add(rules,rule);
}
static GVariant *filter_variant(gpointer filter) {
    GVariant *(*serialize)(gpointer)=lookup("gtk_file_filter_to_gvariant");if(serialize)return serialize(filter);
    const char *(*get_name)(gpointer)=lookup("gtk_file_filter_get_name");
    const char *label=get_name?get_name(filter):NULL;
    GVariantBuilder builder;g_variant_builder_init(&builder,G_VARIANT_TYPE("a(us)"));
    GPtrArray *rules=g_object_get_qdata(filter,filter_rules_key());
    if(rules&&rules->len)for(guint i=0;i<rules->len;i++){FilterRule *rule=g_ptr_array_index(rules,i);g_variant_builder_add(&builder,"(us)",rule->kind,rule->pattern);}
    else g_variant_builder_add(&builder,"(us)",0,"*");
    return g_variant_ref_sink(g_variant_new("(s@a(us))",label?label:"Files",g_variant_builder_end(&builder)));
}
static GQuark folder_key(void){return g_quark_from_static_string("porthole-gtk-explicit-folder-v1");}
static void remember_folder(gpointer widget,const char *folder){if(chooser(widget)&&folder)g_object_set_qdata_full(widget,folder_key(),g_strdup(folder),g_free);}

typedef struct { gchar *id,*label;GPtrArray *values,*labels; } Choice;
static void choice_free(gpointer data) {
    Choice *choice=data;g_free(choice->id);g_free(choice->label);g_ptr_array_unref(choice->values);g_ptr_array_unref(choice->labels);g_free(choice);
}
static GQuark choices_key(void){return g_quark_from_static_string("porthole-file-chooser-choices-v1");}
static void request_choices(JsonBuilder *builder,gpointer widget) {
    GPtrArray *choices=g_object_get_qdata(widget,choices_key());if(!choices||!choices->len)return;
    const char *(*get_choice)(gpointer,const char *)=lookup("gtk_file_chooser_get_choice");
    if(!get_choice)return;
    json_builder_set_member_name(builder,"choices");json_builder_begin_array(builder);
    for(guint i=0;i<choices->len&&i<32;i++) {
        Choice *choice=g_ptr_array_index(choices,i);const char *selected=get_choice(widget,choice->id);
        json_builder_begin_array(builder);json_builder_add_string_value(builder,choice->id);json_builder_add_string_value(builder,choice->label);json_builder_begin_array(builder);
        for(guint j=0;j<choice->values->len;j++) {
            json_builder_begin_array(builder);json_builder_add_string_value(builder,g_ptr_array_index(choice->values,j));json_builder_add_string_value(builder,g_ptr_array_index(choice->labels,j));json_builder_end_array(builder);
        }
        json_builder_end_array(builder);json_builder_add_string_value(builder,selected?selected:(choice->values->len?"":"false"));json_builder_end_array(builder);
    }
    json_builder_end_array(builder);
}
static void apply_choices(gpointer widget,JsonObject *result) {
    GPtrArray *choices=g_object_get_qdata(widget,choices_key());if(!choices)return;
    JsonNode *node=json_object_get_member(result,"choices");if(!node||!JSON_NODE_HOLDS_ARRAY(node))return;
    void (*set_choice)(gpointer,const char *,const char *)=lookup("gtk_file_chooser_set_choice");if(!set_choice)return;
    JsonArray *array=json_node_get_array(node);
    for(guint i=0;i<json_array_get_length(array);i++) {
        JsonNode *item=json_array_get_element(array,i);if(!JSON_NODE_HOLDS_ARRAY(item))continue;
        JsonArray *pair=json_node_get_array(item);if(json_array_get_length(pair)!=2)continue;
        JsonNode *key=json_array_get_element(pair,0),*value=json_array_get_element(pair,1);
        if(json_node_get_value_type(key)!=G_TYPE_STRING||json_node_get_value_type(value)!=G_TYPE_STRING)continue;
        for(guint j=0;j<choices->len;j++) {
            Choice *choice=g_ptr_array_index(choices,j);
            if(g_strcmp0(choice->id,json_node_get_string(key))==0)set_choice(widget,choice->id,json_node_get_string(value));
        }
    }
}
static void request_parent(JsonBuilder *builder,gpointer widget) {
    gpointer (*parent)(gpointer)=lookup("gtk_window_get_transient_for");gpointer window=parent?parent(widget):NULL;if(!window)return;
    gpointer surface=NULL;
    if(major()<=3){gpointer (*get_window)(gpointer)=lookup("gtk_widget_get_window");if(get_window)surface=get_window(window);}
    else {gpointer (*get_surface)(gpointer)=lookup("gtk_native_get_surface");if(get_surface)surface=get_surface(window);}
    if(!surface)return;
    unsigned long (*xid)(gpointer)=lookup(major()==2?"gdk_x11_drawable_get_xid":major()==3?"gdk_x11_window_get_xid":"gdk_x11_surface_get_xid");
    GType type=g_type_from_name(major()==2?"GdkWindow":major()==3?"GdkX11Window":"GdkX11Surface");
    if(xid&&type&&G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)surface,type)) {
        gchar *identity=g_strdup_printf("x11:%lx",xid(surface));member_string(builder,"parent",identity);g_free(identity);
    }
}
static gchar *request_json(gpointer widget) {
    int (*get_action)(gpointer)=lookup("gtk_file_chooser_get_action");
    gboolean (*multiple)(gpointer)=lookup("gtk_file_chooser_get_select_multiple");
    const gchar *(*title)(gpointer)=lookup("gtk_window_get_title");
    if (!title) return NULL;
    int action=0;gboolean choose_multiple=FALSE;
    if(legacy_chooser(widget)) {
        const char *intent=g_object_get_data(widget,"porthole-file-selection-action");
        if(!intent)intent=g_getenv("PORTHOLE_GTK_FILE_SELECTION_ACTION");
        if(intent&&strcmp(intent,"save")==0)action=1;
        else if(intent&&strcmp(intent,"directory")==0)action=2;
        else if(intent&&strcmp(intent,"open")!=0)return NULL;
        gboolean (*legacy_multiple)(gpointer)=lookup("gtk_file_selection_get_select_multiple");
        if(legacy_multiple)choose_multiple=legacy_multiple(widget);
    } else {
        if(!get_action||!multiple)return NULL;
        action=get_action(widget);choose_multiple=multiple(widget);
    }
    if (action<0 || action>3) return NULL;
    JsonBuilder *builder=json_builder_new();json_builder_begin_object(builder);
    member_string(builder,"operation",action==1?"SaveFile":"OpenFile");
    member_string(builder,"title",title(widget)?title(widget):(action==1?"Save":"Open"));
    request_parent(builder,widget);
    json_builder_set_member_name(builder,"options");json_builder_begin_object(builder);
    request_choices(builder,widget);
    member_bool(builder,"multiple",choose_multiple);member_bool(builder,"directory",action>=2);
    GFile *folder=NULL;
    if (!legacy_chooser(widget) && major()<=3) {
        GFile *(*get_folder)(gpointer)=lookup("gtk_file_chooser_get_current_folder_file");
        if (get_folder) folder=get_folder(widget);
    } else if(!legacy_chooser(widget)) {
        GFile *(*get_folder)(gpointer)=lookup("gtk_file_chooser_get_current_folder");
        if (get_folder) folder=get_folder(widget);
    }
    if (folder) { gchar *path=g_file_get_path(folder);member_string(builder,"current_folder",path);g_free(path);g_object_unref(folder); }
    if(legacy_chooser(widget)) {
        const gchar *(*filename)(gpointer)=lookup("gtk_file_selection_get_filename");
        const gchar *initial=filename?filename(widget):NULL;
        if(initial&&*initial) {
            member_string(builder,g_str_has_suffix(initial,"/")?"current_folder":"current_file",initial);
            if(action==1&&!g_str_has_suffix(initial,"/")){gchar *name=g_path_get_basename(initial);member_string(builder,"current_name",name);g_free(name);}
        }
    }
    const char *explicit_folder=g_object_get_qdata(widget,folder_key());
    if(explicit_folder)member_string(builder,"current_folder",explicit_folder);
    if (action==1 && !legacy_chooser(widget)) {
        gchar *(*get_name)(gpointer)=lookup("gtk_file_chooser_get_current_name");
        if (get_name) { gchar *name=get_name(widget);if(name&&*name)member_string(builder,"current_name",name);g_free(name); }
        else member_string(builder,"current_name",g_object_get_data(widget,"porthole-gtk-current-name"));
    }
    GVariant *(*serialize)(gpointer)=filter_variant;
    gpointer (*get_filters)(gpointer)=lookup("gtk_file_chooser_list_filters");
    GListModel *model=NULL;GSList *list=NULL;
    if (!legacy_chooser(widget)) {
        if (major()<=3 && get_filters) list=get_filters(widget);
        if (major()==4) { GListModel *(*filters4)(gpointer)=lookup("gtk_file_chooser_get_filters");if(filters4)model=filters4(widget); }
        guint count=model?g_list_model_get_n_items(model):g_slist_length(list);
        if (count) {
            json_builder_set_member_name(builder,"filters");json_builder_begin_array(builder);
            for (guint i=0;i<count&&i<64;i++) {
                gpointer filter=model?g_list_model_get_item(model,i):g_slist_nth_data(list,i);
                GVariant *value=serialize(filter);
                if (value) {
                    JsonNode *node=json_gvariant_serialize(value);
                    if (node) json_builder_add_value(builder,node);
                    g_variant_unref(value);
                }
                if (model) g_object_unref(filter);
            }
            json_builder_end_array(builder);
        }
        g_slist_free(list);if(model)g_object_unref(model);
    }
    gpointer (*selected_filter)(gpointer)=lookup("gtk_file_chooser_get_filter");
    gpointer current=selected_filter&&!legacy_chooser(widget)?selected_filter(widget):NULL;
    if(serialize&&current){GVariant *value=serialize(current);if(value){json_builder_set_member_name(builder,"current_filter");json_builder_add_value(builder,json_gvariant_serialize(value));g_variant_unref(value);}}
    json_builder_end_object(builder);json_builder_end_object(builder);
    JsonGenerator *generator=json_generator_new();JsonNode *root=json_builder_get_root(builder);
    json_generator_set_root(generator,root);gchar *result=json_generator_to_data(generator,NULL);
    json_node_free(root);g_object_unref(generator);g_object_unref(builder);return result;
}
static int accepted_response(gpointer widget) {
    if(legacy_chooser(widget))return -5;
    gpointer (*button)(gpointer,int)=lookup("gtk_dialog_get_widget_for_response");
    const int codes[]={-3,-5,-8,-10};
    if(button)for(guint i=0;i<G_N_ELEMENTS(codes);i++)if(button(widget,codes[i]))return codes[i];
    return -3;
}
static gpointer embedded_chooser(gpointer widget,guint depth) {
    if(depth>16)return NULL;
    GType chooser_type=g_type_from_name("GtkFileChooserWidget");
    if(chooser_type && G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,chooser_type))return widget;
    GType container_type=g_type_from_name("GtkContainer");
    if(!container_type || !G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,container_type))return NULL;
    GList *(*children)(gpointer)=lookup("gtk_container_get_children");if(!children)return NULL;
    GList *list=children(widget);gpointer found=NULL;
    for(GList *item=list;item&&!found;item=item->next)found=embedded_chooser(item->data,depth+1);
    g_list_free(list);return found;
}
static void apply_filter(gpointer widget,JsonObject *result) {
    if(legacy_chooser(widget))return;
    JsonNode *selected=json_object_get_member(result,"current_filter");if(!selected||!JSON_NODE_HOLDS_ARRAY(selected))return;
    GVariant *(*serialize)(gpointer)=filter_variant;
    void (*set_filter)(gpointer,gpointer)=lookup("gtk_file_chooser_set_filter");
    if(!serialize||!set_filter)return;
    GSList *list=NULL;GListModel *model=NULL;
    if(major()<=3){GSList *(*filters)(gpointer)=lookup("gtk_file_chooser_list_filters");if(filters)list=filters(widget);}
    else {GListModel *(*filters)(gpointer)=lookup("gtk_file_chooser_get_filters");if(filters)model=filters(widget);}
    guint count=model?g_list_model_get_n_items(model):g_slist_length(list);
    for(guint i=0;i<count;i++) {
        gpointer filter=model?g_list_model_get_item(model,i):g_slist_nth_data(list,i);GVariant *value=serialize(filter);gboolean match=FALSE;
        if(value){JsonNode *candidate=json_gvariant_serialize(value);match=json_node_equal(selected,candidate);json_node_free(candidate);g_variant_unref(value);}
        if(match)set_filter(widget,filter);
        if(model)g_object_unref(filter);
        if(match)break;
    }
    g_slist_free(list);if(model)g_object_unref(model);
}
static gpointer stock_button(gpointer widget,const char *stock,guint depth) {
    if(depth>16)return NULL;
    GType button=g_type_from_name("GtkButton");
    if(button&&G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,button)) {
        const char *(*label)(gpointer)=lookup("gtk_button_get_label");
        gboolean (*uses_stock)(gpointer)=lookup("gtk_button_get_use_stock");
        if(label&&uses_stock&&uses_stock(widget)&&g_strcmp0(label(widget),stock)==0)return widget;
    }
    GType container=g_type_from_name("GtkContainer");
    if(!container||!G_TYPE_CHECK_INSTANCE_TYPE((GTypeInstance *)widget,container))return NULL;
    GList *(*children)(gpointer)=lookup("gtk_container_get_children");if(!children)return NULL;
    GList *list=children(widget);gpointer found=NULL;
    for(GList *item=list;item&&!found;item=item->next)found=stock_button(item->data,stock,depth+1);
    g_list_free(list);return found;
}
static void observed_response(gpointer widget,int response,gpointer data) {
    (void)widget;(void)response;*(gboolean *)data=TRUE;
}
typedef struct {gpointer widget;guint64 generation;} Completion;
static void completed(GObject *process,GAsyncResult *result,gpointer data) {
    Completion *completion=data;gpointer widget=completion->widget;
    Selection *state=selection(widget);gchar *output=NULL;GError *error=NULL;
    gboolean relock=state&&state->released_gdk;
    void (*enter)(void)=lookup("gdk_threads_enter"),(*leave)(void)=lookup("gdk_threads_leave");
    if(relock&&enter)enter();
    gboolean ok=g_subprocess_communicate_utf8_finish(G_SUBPROCESS(process),result,&output,NULL,&error);
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole complete ok=%d bytes=%lu\n",ok,(unsigned long)(output?strlen(output):0));
    if (state && state->running && state->generation==completion->generation) {
        state->running=FALSE;state->response=-6;
        if (ok && output && strlen(output)<=262144 && !state->destroyed) {
            JsonParser *parser=json_parser_new();
            if(json_parser_load_from_data(parser,output,-1,NULL)) {
                JsonNode *root=json_parser_get_root(parser);
                if(JSON_NODE_HOLDS_OBJECT(root)) {
                    JsonObject *object=json_node_get_object(root);
                    JsonNode *response=json_object_get_member(object,"response");
                    JsonNode *files=json_object_get_member(object,"files");
                    if(response && JSON_NODE_HOLDS_VALUE(response) && json_node_get_int(response)==0 && files && JSON_NODE_HOLDS_ARRAY(files)) {
                        JsonArray *array=json_node_get_array(files);guint count=json_array_get_length(array);
                        if (count && count<=1024) {
                            gboolean valid=TRUE;
                            for(guint i=0;i<count;i++) {
                                JsonNode *item=json_array_get_element(array,i);
                                if(!JSON_NODE_HOLDS_VALUE(item)||json_node_get_value_type(item)!=G_TYPE_STRING){valid=FALSE;break;}
                                const gchar *path=json_node_get_string(item);
                                if(!g_str_has_prefix(path,"/Mac/")||strstr(path,"/../")){valid=FALSE;break;}
                            }
                            if(valid) {
                                g_ptr_array_set_size(state->files,0);
                                for(guint i=0;i<count;i++)g_ptr_array_add(state->files,g_strdup(json_array_get_string_element(array,i)));
                                apply_choices(widget,object);apply_filter(widget,object);
                                state->accepted=TRUE;state->response=accepted_response(widget);
                            }
                        }
                    }
                }
            }
            g_object_unref(parser);
        }
        if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole response %d\n",state->response);
        Run *run=state->run;
        if(run&&run->generation==completion->generation){run->response=state->response;g_main_loop_quit(run->loop);}
        if (!state->destroyed) {
            gboolean activated=FALSE;
            if(legacy_chooser(widget)) {
                gpointer (*button)(gpointer,int)=lookup("gtk_dialog_get_widget_for_response");
                gpointer target=button?button(widget,state->response):NULL;
                if(!target)target=stock_button(widget,state->accepted?"gtk-ok":"gtk-cancel",0);
                if(target){g_signal_emit_by_name(target,"clicked");activated=TRUE;}
                if(state->accepted)state->response=-5;
                // GtkFileSelection's button callback is the legacy API. Its
                // dialog response may be absent when the app replaces buttons.
            } else if(state->accepted) {
                gpointer (*button)(gpointer,int)=lookup("gtk_dialog_get_widget_for_response");
                void (*sensitive)(gpointer,gboolean)=lookup("gtk_widget_set_sensitive");
                gpointer accept=button?button(widget,state->response):NULL;
                if(accept && sensitive) {
                    gboolean observed=FALSE;
                    gulong observer=g_signal_connect(widget,"response",G_CALLBACK(observed_response),&observed);
                    sensitive(accept,TRUE);
                    if(major()==4) {
                        gboolean (*activate)(gpointer,const char *,const char *,...)=lookup("gtk_widget_activate_action");
                        if(activate)activated=activate(widget,"response.activate",NULL);
                    } else {
                        // GTK3 exposes the equivalent request through its
                        // chooser embed interface. Probe the signal at runtime;
                        // never depend on private layout or a library version.
                        gpointer embedded=embedded_chooser(widget,0);
                        if(embedded && g_signal_lookup("response-requested",G_OBJECT_TYPE(embedded))) {
                            g_signal_emit_by_name(embedded,"response-requested");activated=TRUE;
                        }
                    }
                    if(activated && !observed && !state->destroyed)g_signal_emit_by_name(widget,"response",state->response);
                    if(g_signal_handler_is_connected(widget,observer))g_signal_handler_disconnect(widget,observer);
                }
                if(!activated){state->accepted=FALSE;state->response=-6;}
            }
            if(!activated)g_signal_emit_by_name(widget,"response",state->response);
        }
        if(run&&state->generation==completion->generation)run->response=state->response;
    }
    if(error)g_error_free(error);
    g_free(output);g_object_unref(widget);g_free(completion);
    if(relock&&leave)leave();
}
static gboolean begin(gpointer widget) {
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole begin GTK%u\n",major());
    Selection *state=selection(widget);
    if(state&&state->running)return TRUE;
    gchar *request=request_json(widget);if(!request){if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole chooser request unsupported\n");return FALSE;}
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole chooser request built bytes=%lu\n",(unsigned long)strlen(request));
    if(!state) {
        state=g_new0(Selection,1);state->files=g_ptr_array_new_with_free_func(g_free);
        g_object_set_qdata_full(widget,selection_key(),state,selection_free);
    }
    state->accepted=FALSE;state->destroyed=FALSE;state->response=-6;
    if(state->process){g_object_unref(state->process);state->process=NULL;}
    GError *error=NULL;
    const char *command=g_getenv("PORTHOLE_FILE_DIALOG_CLIENT");if(!command)command="/usr/local/bin/porthole-file-dialog";
    state->process=g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE|G_SUBPROCESS_FLAGS_STDOUT_PIPE|G_SUBPROCESS_FLAGS_STDERR_SILENCE,&error,"python3",command,"--json",NULL);
    if(!state->process){if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0)&&error)fprintf(stderr,"Porthole chooser spawn error domain=%u code=%d\n",error->domain,error->code);if(error)g_error_free(error);g_free(request);return FALSE;}
    state->running=TRUE;state->generation++;
    Completion *completion=g_new0(Completion,1);completion->widget=g_object_ref(widget);completion->generation=state->generation;
    g_subprocess_communicate_utf8_async(state->process,request,NULL,completed,completion);g_free(request);return TRUE;
}
static void stop(gpointer widget) {
    Selection *state=selection(widget);
    if(state)state->destroyed=TRUE;
    if(state&&state->running){
        state->destroyed=TRUE;state->running=FALSE;state->generation++;state->accepted=FALSE;state->response=-6;g_ptr_array_set_size(state->files,0);
        if(state->run){state->run->response=-6;g_main_loop_quit(state->run->loop);}
        if(state->process)g_subprocess_force_exit(state->process);
    }
}
int gtk_dialog_run(gpointer widget) {
    Selection *existing=selection(widget);if(chooser(widget)&&existing&&existing->run)return -6;
    if(chooser(widget))g_object_ref(widget);
    gboolean adapted=chooser(widget)&&begin(widget);
    if(adapted) {
        Selection *state=selection(widget);
        Run run={g_main_loop_new(g_main_context_get_thread_default(),FALSE),state->generation,state->response};state->run=&run;
        if(state->running) {
            void (*leave)(void)=lookup("gdk_threads_leave"),(*enter)(void)=lookup("gdk_threads_enter");
            state->released_gdk=leave&&enter;
            if(state->released_gdk)leave();
            g_main_loop_run(run.loop);
            if(state->released_gdk)enter();
            state->released_gdk=FALSE;
        }
        state->run=NULL;g_main_loop_unref(run.loop);int response=run.response;g_object_unref(widget);return response;
    }
    if(chooser(widget))g_object_unref(widget);
    int (*original)(gpointer)=lookup("gtk_dialog_run");return original?original(widget):-6;
}

void gtk_widget_show(gpointer widget) {
    if(chooser(widget)&&begin(widget))return;
    void (*original)(gpointer)=lookup("gtk_widget_show");if(original)original(widget);
}
void gtk_widget_show_all(gpointer widget) {
    if(chooser(widget)&&begin(widget))return;
    void (*original)(gpointer)=lookup("gtk_widget_show_all");if(original)original(widget);
}
void gtk_window_present(gpointer widget) {
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole GTK present chooser=%d\n",chooser(widget));
    if(chooser(widget)&&begin(widget))return;
    void (*original)(gpointer)=lookup("gtk_window_present");if(original)original(widget);
}
void gtk_widget_set_visible(gpointer widget,gboolean visible) {
    if(visible&&chooser(widget)&&begin(widget))return;
    if(!visible&&chooser(widget))stop(widget);
    void (*original)(gpointer,gboolean)=lookup("gtk_widget_set_visible");if(original)original(widget,visible);
}
void gtk_widget_destroy(gpointer widget) {
    if(chooser(widget))stop(widget);
    void (*original)(gpointer)=lookup("gtk_widget_destroy");if(original)original(widget);
}
void gtk_window_destroy(gpointer widget) {
    if(chooser(widget))stop(widget);
    void (*original)(gpointer)=lookup("gtk_window_destroy");if(original)original(widget);
}
void gtk_widget_hide(gpointer widget) {
    if(chooser(widget))stop(widget);
    void (*original)(gpointer)=lookup("gtk_widget_hide");if(original)original(widget);
}
gchar *gtk_file_chooser_get_filename(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted&&state->files->len)return g_strdup(g_ptr_array_index(state->files,0));
    gchar *(*original)(gpointer)=lookup("gtk_file_chooser_get_filename");return original?original(widget):NULL;
}
gchar *gtk_file_chooser_get_uri(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted&&state->files->len)return g_filename_to_uri(g_ptr_array_index(state->files,0),NULL,NULL);
    gchar *(*original)(gpointer)=lookup("gtk_file_chooser_get_uri");return original?original(widget):NULL;
}
GFile *gtk_file_chooser_get_file(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted&&state->files->len)return g_file_new_for_path(g_ptr_array_index(state->files,0));
    GFile *(*original)(gpointer)=lookup("gtk_file_chooser_get_file");return original?original(widget):NULL;
}
GSList *gtk_file_chooser_get_filenames(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted) {
        GSList *list=NULL;for(guint i=0;i<state->files->len;i++)list=g_slist_append(list,g_strdup(g_ptr_array_index(state->files,i)));return list;
    }
    GSList *(*original)(gpointer)=lookup("gtk_file_chooser_get_filenames");return original?original(widget):NULL;
}
GSList *gtk_file_chooser_get_uris(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted) {
        GSList *list=NULL;for(guint i=0;i<state->files->len;i++)list=g_slist_append(list,g_filename_to_uri(g_ptr_array_index(state->files,i),NULL,NULL));return list;
    }
    GSList *(*original)(gpointer)=lookup("gtk_file_chooser_get_uris");return original?original(widget):NULL;
}
gpointer gtk_file_chooser_get_files(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted) {
        if(major()==4) {
            GListStore *list=g_list_store_new(G_TYPE_FILE);
            for(guint i=0;i<state->files->len;i++){GFile *file=g_file_new_for_path(g_ptr_array_index(state->files,i));g_list_store_append(list,file);g_object_unref(file);}return list;
        }
        GSList *list=NULL;for(guint i=0;i<state->files->len;i++)list=g_slist_append(list,g_file_new_for_path(g_ptr_array_index(state->files,i)));return list;
    }
    gpointer (*original)(gpointer)=lookup("gtk_file_chooser_get_files");return original?original(widget):NULL;
}
void gtk_file_chooser_add_choice(gpointer widget,const char *id,const char *label,const char **values,const char **labels) {
    void (*original)(gpointer,const char *,const char *,const char **,const char **)=lookup("gtk_file_chooser_add_choice");
    if(original)original(widget,id,label,values,labels);
    if(!chooser(widget)||!id||!label)return;
    GPtrArray *choices=g_object_get_qdata(widget,choices_key());
    if(!choices){choices=g_ptr_array_new_with_free_func(choice_free);g_object_set_qdata_full(widget,choices_key(),choices,(GDestroyNotify)g_ptr_array_unref);}
    for(guint i=0;i<choices->len;i++)if(g_strcmp0(((Choice *)g_ptr_array_index(choices,i))->id,id)==0)return;
    if(choices->len>=32)return;
    Choice *choice=g_new0(Choice,1);choice->id=g_strdup(id);choice->label=g_strdup(label);choice->values=g_ptr_array_new_with_free_func(g_free);choice->labels=g_ptr_array_new_with_free_func(g_free);
    for(guint i=0;values&&labels&&values[i]&&labels[i]&&i<128;i++){g_ptr_array_add(choice->values,g_strdup(values[i]));g_ptr_array_add(choice->labels,g_strdup(labels[i]));}
    g_ptr_array_add(choices,choice);
}
void gtk_file_chooser_remove_choice(gpointer widget,const char *id) {
    void (*original)(gpointer,const char *)=lookup("gtk_file_chooser_remove_choice");if(original)original(widget,id);
    GPtrArray *choices=G_IS_OBJECT(widget)?g_object_get_qdata(widget,choices_key()):NULL;
    if(choices)for(guint i=0;i<choices->len;i++)if(g_strcmp0(((Choice *)g_ptr_array_index(choices,i))->id,id)==0){g_ptr_array_remove_index(choices,i);break;}
}
void gtk_file_filter_add_pattern(gpointer filter,const char *pattern) {
    void (*original)(gpointer,const char *)=lookup("gtk_file_filter_add_pattern");if(original)original(filter,pattern);remember_rule(filter,0,pattern);
}
void gtk_file_filter_add_mime_type(gpointer filter,const char *mime) {
    void (*original)(gpointer,const char *)=lookup("gtk_file_filter_add_mime_type");if(original)original(filter,mime);remember_rule(filter,1,mime);
}
void gtk_file_chooser_set_current_name(gpointer widget,const char *name) {
    void (*original)(gpointer,const char *)=lookup("gtk_file_chooser_set_current_name");if(original)original(widget,name);
    if(chooser(widget))g_object_set_data_full(widget,"porthole-gtk-current-name",g_strdup(name),g_free);
}
gboolean gtk_file_chooser_set_current_folder(gpointer widget,gpointer folder,...) {
    gboolean result=FALSE;
    if(major()==4){va_list args;va_start(args,folder);GError **error=va_arg(args,GError **);va_end(args);gboolean (*original)(gpointer,gpointer,GError **)=lookup("gtk_file_chooser_set_current_folder");if(original)result=original(widget,folder,error);if(result&&folder){gchar *path=g_file_get_path(folder);remember_folder(widget,path);g_free(path);}}
    else{gboolean (*original)(gpointer,const char *)=lookup("gtk_file_chooser_set_current_folder");if(original)result=original(widget,folder);if(result)remember_folder(widget,folder);}
    return result;
}
gboolean gtk_file_chooser_set_current_folder_file(gpointer widget,GFile *folder,GError **error) {
    gboolean (*original)(gpointer,GFile *,GError **)=lookup("gtk_file_chooser_set_current_folder_file");gboolean result=original?original(widget,folder,error):FALSE;
    if(result){gchar *path=g_file_get_path(folder);remember_folder(widget,path);g_free(path);}return result;
}
gboolean gtk_file_chooser_set_current_folder_uri(gpointer widget,const char *uri) {
    gboolean (*original)(gpointer,const char *)=lookup("gtk_file_chooser_set_current_folder_uri");gboolean result=original?original(widget,uri):FALSE;
    if(result){gchar *path=g_filename_from_uri(uri,NULL,NULL);remember_folder(widget,path);g_free(path);}return result;
}
const gchar *gtk_file_selection_get_filename(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted&&state->files->len)return g_ptr_array_index(state->files,0);
    const gchar *(*original)(gpointer)=lookup("gtk_file_selection_get_filename");return original?original(widget):NULL;
}
gchar **gtk_file_selection_get_selections(gpointer widget) {
    Selection *state=selection(widget);if(state&&state->accepted){gchar **files=g_new0(gchar *,state->files->len+1);for(guint i=0;i<state->files->len;i++)files[i]=g_strdup(g_ptr_array_index(state->files,i));return files;}
    gchar **(*original)(gpointer)=lookup("gtk_file_selection_get_selections");return original?original(widget):NULL;
}
gboolean g_module_symbol(GModule *module,const gchar *name,gpointer *symbol) {
    gboolean (*original)(GModule *,const gchar *,gpointer *)=dlsym(RTLD_NEXT,"g_module_symbol");
    if(!original||!original(module,name,symbol))return FALSE;
    if(g_str_has_prefix(name,"gtk_"))gtk_module=module;
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0) && strstr(name,"present"))fprintf(stderr,"Porthole symbol %s\n",name);
#define WRAP(n) if(strcmp(name,#n)==0){*symbol=(gpointer)n;return TRUE;}
    WRAP(gtk_file_filter_add_pattern) WRAP(gtk_file_filter_add_mime_type)
    WRAP(gtk_file_chooser_set_current_name) WRAP(gtk_file_chooser_set_current_folder) WRAP(gtk_file_chooser_set_current_folder_file) WRAP(gtk_file_chooser_set_current_folder_uri)
    WRAP(gtk_file_selection_get_filename) WRAP(gtk_file_selection_get_selections)
    WRAP(gtk_file_chooser_add_choice) WRAP(gtk_file_chooser_remove_choice)
    WRAP(gtk_dialog_run) WRAP(gtk_widget_show) WRAP(gtk_widget_show_all) WRAP(gtk_window_present)
    WRAP(gtk_widget_set_visible) WRAP(gtk_widget_hide) WRAP(gtk_widget_destroy) WRAP(gtk_window_destroy)
    WRAP(gtk_file_chooser_get_filename) WRAP(gtk_file_chooser_get_filenames) WRAP(gtk_file_chooser_get_uri)
    WRAP(gtk_file_chooser_get_uris) WRAP(gtk_file_chooser_get_file) WRAP(gtk_file_chooser_get_files)
#undef WRAP
    return TRUE;
}

/* Tcl/Tk's public initialization boundary keeps ordinary Tk chooser commands
 * intact for callers, including tkinter, without inspecting application code. */
typedef struct { gpointer init,eval; } TkFunctions;
static int loaded_tk(struct dl_phdr_info *info,size_t size,void *data) {
    (void)size;
    const char *base=strrchr(info->dlpi_name,'/');base=base?base+1:info->dlpi_name;
    if((!g_str_has_prefix(base,"libtk")&&!g_str_has_prefix(base,"libtcl"))||!strstr(base,".so"))return 0;
    void *handle=dlopen(info->dlpi_name,RTLD_LAZY|RTLD_NOLOAD);if(!handle)return 0;
    TkFunctions *functions=data;
    if(!functions->init)functions->init=dlsym(handle,"Tk_Init");
    if(!functions->eval)functions->eval=dlsym(handle,"Tcl_EvalFile");
    dlclose(handle);return functions->init&&functions->eval;
}
int Tk_Init(gpointer interpreter) {
    TkFunctions functions={dlsym(RTLD_NEXT,"Tk_Init"),dlsym(RTLD_NEXT,"Tcl_EvalFile")};
    // Python loads _tkinter/Tk locally; RTLD_NEXT alone cannot see its scope.
    if(!functions.init||!functions.eval)dl_iterate_phdr(loaded_tk,&functions);
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole Tk symbols init=%d eval=%d\n",functions.init!=NULL,functions.eval!=NULL);
    int (*original)(gpointer)=functions.init;
    if(!original)return 1;
    int status=original(interpreter);
    if((g_strcmp0(g_getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0))fprintf(stderr,"Porthole Tk initialization status=%d\n",status);
    if(status!=0)return status;
    int (*eval_file)(gpointer,const char *)=functions.eval;
    const char *script=g_getenv("PORTHOLE_TK_FILE_DIALOGS");
    if(!script)script="/usr/local/lib/porthole-tk-choosers.tcl";
    if (!eval_file) return 1;
    status = eval_file(interpreter, script);
    const char *native_ui = "/usr/local/lib/porthole-tk-ui.tcl";
    if (!status && g_strcmp0(g_getenv("PORTHOLE_NATIVE_UI"), "0") &&
        g_file_test(native_ui, G_FILE_TEST_IS_REGULAR))
        status = eval_file(interpreter, native_ui);
    return status;
}
