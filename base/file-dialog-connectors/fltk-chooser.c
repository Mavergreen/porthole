/* FLTK's public chooser ABI uses only pointers/integers at these boundaries.
 * No toolkit headers, object layout or GTK fallback are required. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <link.h>
#include <gio/gio.h>
#include <json-glib/json-glib.h>
#include <string.h>
#include <stdlib.h>

typedef struct State State;
struct State {
    gint refs;
    gpointer object;
    gboolean native,alive,pending,ready;
    guint64 generation;
    int status,filter_index;
    GPtrArray *files;
    JsonArray *request_filters;
    gchar *filters,*initial;
    void (*callback)(gpointer,gpointer);
    gpointer callback_data;
    GSubprocess *process;
    GMainContext *context;
};
static GHashTable *states;
static guint pending_count;
static State *retain(State *s){g_atomic_int_inc(&s->refs);return s;}
static void release(gpointer data){State *s=data;if(!g_atomic_int_dec_and_test(&s->refs))return;if(s->process)g_object_unref(s->process);if(s->context)g_main_context_unref(s->context);g_ptr_array_unref(s->files);if(s->request_filters)json_array_unref(s->request_filters);g_free(s->filters);g_free(s->initial);g_free(s);}
static State *find(gpointer object){return states?g_hash_table_lookup(states,object):NULL;}
static State *get(gpointer object,gboolean native){
    State *s=find(object);if(s)return s;
    if(!states)states=g_hash_table_new_full(g_direct_hash,g_direct_equal,NULL,release);
    s=g_new0(State,1);s->refs=1;s->object=object;s->native=native;s->alive=TRUE;s->files=g_ptr_array_new_with_free_func(g_free);g_hash_table_insert(states,object,s);return s;
}
static void cancel(State *s){if(s&&s->pending){s->pending=FALSE;s->generation++;pending_count--;if(s->process)g_subprocess_force_exit(s->process);}}
static void destroyed(gpointer object){State *s=find(object);if(s){s->alive=FALSE;cancel(s);g_hash_table_remove(states,object);}}
static void *symbol(const char *name){return dlsym(RTLD_NEXT,name);}
static const char *text_value(gpointer object,const char *name){const char *(*fn)(gpointer)=symbol(name);return fn?fn(object):NULL;}
static int int_value(gpointer object,const char *name,int fallback){int (*fn)(gpointer)=symbol(name);return fn?fn(object):fallback;}
static void text(JsonBuilder *b,const char *key,const char *value){if(value&&g_utf8_validate(value,-1,NULL)){json_builder_set_member_name(b,key);json_builder_add_string_value(b,value);}}
static void boolean(JsonBuilder *b,const char *key,gboolean value){json_builder_set_member_name(b,key);json_builder_add_boolean_value(b,value);}
static gboolean add_patterns(JsonBuilder *b,const char *pattern,guint *count,guint depth){
    if(depth>8||*count>=128)return FALSE;
    const char *left=strchr(pattern,'{'),*right=left?strchr(left+1,'}'):NULL;
    if(left&&right){gchar *body=g_strndup(left+1,right-left-1),**parts=g_strsplit(body,",",-1),*prefix=g_strndup(pattern,left-pattern);gboolean ok=TRUE;
        for(guint i=0;parts[i]&&ok;i++){gchar *expanded=g_strconcat(prefix,parts[i],right+1,NULL);ok=add_patterns(b,expanded,count,depth+1);g_free(expanded);}g_free(prefix);g_strfreev(parts);g_free(body);return ok;}
    json_builder_begin_array(b);json_builder_add_int_value(b,0);json_builder_add_string_value(b,*pattern?pattern:"*");json_builder_end_array(b);(*count)++;return TRUE;
}
static gboolean filters_json(JsonBuilder *b,const char *raw,gboolean native){
    if(!raw||!*raw)return TRUE;
    gchar **rows=g_strsplit(raw,native?"\n":"\t",-1);json_builder_set_member_name(b,"filters");json_builder_begin_array(b);gboolean ok=TRUE;
    for(guint i=0;rows[i]&&i<64&&ok;i++){
        if(!*rows[i])continue;
        gchar *label=g_strdup(rows[i]),*pattern=NULL;
        if(native){gchar *tab=strchr(label,'\t');if(tab){*tab=0;pattern=g_strdup(tab+1);}else pattern=g_strdup(label);}
        else {gchar *left=strrchr(label,'('),*right=strrchr(label,')');if(left&&right&&right>left)pattern=g_strndup(left+1,right-left-1);else pattern=g_strdup(label);}
        json_builder_begin_array(b);json_builder_add_string_value(b,*label?label:"Files");json_builder_begin_array(b);guint count=0;ok=add_patterns(b,pattern,&count,0);json_builder_end_array(b);json_builder_end_array(b);g_free(label);g_free(pattern);
    }
    if(native){json_builder_begin_array(b);json_builder_add_string_value(b,"All Files");json_builder_begin_array(b);json_builder_begin_array(b);json_builder_add_int_value(b,0);json_builder_add_string_value(b,"*");json_builder_end_array(b);json_builder_end_array(b);json_builder_end_array(b);}
    json_builder_end_array(b);g_strfreev(rows);return ok;
}
static gchar *request_json(State *s){
    int type=int_value(s->object,s->native?"_ZNK22Fl_Native_File_Chooser4typeEv":"_ZN15Fl_File_Chooser4typeEv",-1);
    if(type<0|| (s->native&&type>5))return NULL;
    /* Public Fl_Native_File_Chooser::Type and Fl_File_Chooser::MULTI/CREATE/DIRECTORY. */
    gboolean directory=s->native?(type==1||type==3||type==5):((type&4)!=0);
    gboolean multiple=s->native?(type==2||type==3):((type&1)!=0);
    gboolean save=s->native?type==4:((type&2)!=0&&!directory);
    if(save&&multiple)return NULL;
    const char *title=text_value(s->object,s->native?"_ZNK22Fl_Native_File_Chooser5titleEv":"_ZN15Fl_File_Chooser5labelEv");
    const char *folder=text_value(s->object,s->native?"_ZNK22Fl_Native_File_Chooser9directoryEv":"_ZN15Fl_File_Chooser9directoryEv");
    const char *preset=s->native?text_value(s->object,"_ZNK22Fl_Native_File_Chooser11preset_fileEv"):s->initial;
    const char *filters=s->filters?s->filters:text_value(s->object,s->native?"_ZNK22Fl_Native_File_Chooser6filterEv":"_ZN15Fl_File_Chooser6filterEv");
    JsonBuilder *b=json_builder_new();json_builder_begin_object(b);text(b,"operation",save?"SaveFile":"OpenFile");text(b,"title",title?title:(save?"Save":"Open"));text(b,"parent","");json_builder_set_member_name(b,"options");json_builder_begin_object(b);
    boolean(b,"multiple",multiple);boolean(b,"directory",directory);text(b,"current_folder",folder);
    if(save&&preset&&*preset){gchar *name=g_path_get_basename(preset);text(b,"current_name",name);g_free(name);}
    gboolean ok=filters_json(b,filters,s->native);json_builder_end_object(b);json_builder_end_object(b);
    JsonNode *node=json_builder_get_root(b);
    JsonObject *options=json_object_get_object_member(json_node_get_object(node),"options");
    if(s->request_filters){json_array_unref(s->request_filters);s->request_filters=NULL;}
    if(json_object_has_member(options,"filters")){
        s->request_filters=json_array_ref(json_object_get_array_member(options,"filters"));
        s->filter_index=int_value(s->object,s->native?"_ZNK22Fl_Native_File_Chooser12filter_valueEv":"_ZN15Fl_File_Chooser12filter_valueEv",0);
        if(s->filter_index>=0&&(guint)s->filter_index<json_array_get_length(s->request_filters))json_object_set_member(options,"current_filter",json_node_copy(json_array_get_element(s->request_filters,s->filter_index)));
    }
    JsonGenerator *g=json_generator_new();json_generator_set_root(g,node);gchar *json=ok?json_generator_to_data(g,NULL):NULL;json_node_free(node);g_object_unref(g);g_object_unref(b);return json;
}
typedef struct {State *state;guint64 generation;} Completion;
static void completed(GObject *process,GAsyncResult *result,gpointer data){
    Completion *c=data;State *s=c->state;gchar *output=NULL;gboolean ok=g_subprocess_communicate_utf8_finish(G_SUBPROCESS(process),result,&output,NULL,NULL);
    if(s->alive&&s->pending&&s->generation==c->generation){
        s->pending=FALSE;pending_count--;s->ready=TRUE;s->status=2;g_ptr_array_set_size(s->files,0);
        if(ok&&output&&strlen(output)<=1048576){JsonParser *parser=json_parser_new();if(json_parser_load_from_data(parser,output,-1,NULL)&&JSON_NODE_HOLDS_OBJECT(json_parser_get_root(parser))){JsonObject *object=json_node_get_object(json_parser_get_root(parser));JsonNode *status=json_object_get_member(object,"response"),*files=json_object_get_member(object,"files");
            if(status&&JSON_NODE_HOLDS_VALUE(status)&&json_node_get_value_type(status)==G_TYPE_INT64){gint64 code=json_node_get_int(status);if(code>=0&&code<=2)s->status=code;}
            if(s->status==0&&files&&JSON_NODE_HOLDS_ARRAY(files)){JsonArray *a=json_node_get_array(files);guint count=json_array_get_length(a);if(!count||count>1024)s->status=2;
                for(guint i=0;i<count&&s->status==0;i++){JsonNode *n=json_array_get_element(a,i);if(!JSON_NODE_HOLDS_VALUE(n)||json_node_get_value_type(n)!=G_TYPE_STRING){s->status=2;break;}const char *path=json_node_get_string(n);if(!g_str_has_prefix(path,"/Mac/")||strstr(path,"/../")||g_str_has_suffix(path,"/..")){s->status=2;break;}g_ptr_array_add(s->files,g_strdup(path));}
            }else if(s->status==0)s->status=2;
        }
        if(s->status==0&&s->request_filters&&JSON_NODE_HOLDS_OBJECT(json_parser_get_root(parser))){
            JsonNode *selected=json_object_get_member(json_node_get_object(json_parser_get_root(parser)),"current_filter");
            for(guint i=0;selected&&i<json_array_get_length(s->request_filters);i++)if(json_node_equal(selected,json_array_get_element(s->request_filters,i))){s->filter_index=i;break;}
        }
        g_object_unref(parser);}
        if(s->status!=0)g_ptr_array_set_size(s->files,0);
        if(!s->native&&s->status==0&&s->callback)s->callback(s->object,s->callback_data);
    }
    g_free(output);release(s);g_free(c);
}
static gboolean start(State *s){
    if(s->pending)return TRUE;
    gchar *request=request_json(s);if(!request)return FALSE;
    if(s->process){g_object_unref(s->process);s->process=NULL;}if(s->context)g_main_context_unref(s->context);s->context=g_main_context_ref_thread_default();
    const char *client=g_getenv("PORTHOLE_FILE_DIALOG_CLIENT");if(!client)client="/usr/local/bin/porthole-file-dialog";
    s->process=g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE|G_SUBPROCESS_FLAGS_STDOUT_PIPE|G_SUBPROCESS_FLAGS_STDERR_SILENCE,NULL,"python3",client,"--json",NULL);
    if(!s->process){g_free(request);return FALSE;}
    s->ready=FALSE;s->pending=TRUE;s->generation++;pending_count++;g_ptr_array_set_size(s->files,0);
    Completion *c=g_new0(Completion,1);c->state=retain(s);c->generation=s->generation;g_subprocess_communicate_utf8_async(s->process,request,NULL,completed,c);g_free(request);return TRUE;
}
static void pump(void){
    if(!states||!pending_count)return;
    GList *list=g_hash_table_get_values(states);for(GList *p=list;p;p=p->next)retain(p->data);
    for(GList *p=list;p;p=p->next){State *s=p->data;if(s->context&&s->pending)while(g_main_context_pending(s->context))g_main_context_iteration(s->context,FALSE);release(s);}g_list_free(list);
}
static double wait_for_events(double timeout){double (*wait)(double)=symbol("_ZN2Fl4waitEd");pump();double result=wait?wait(timeout):0;pump();if(result==0&&pending_count)g_usleep(1000);return result;}
int native_show(gpointer object) __asm__("_ZN22Fl_Native_File_Chooser4showEv");
int native_show(gpointer object){State *s=retain(get(object,TRUE));if(!start(s)){release(s);int (*original)(gpointer)=symbol("_ZN22Fl_Native_File_Chooser4showEv");return original?original(object):-1;}while(s->alive&&s->pending)wait_for_events(.01);int result=s->alive?(s->status==0?0:s->status==1?1:-1):1;release(s);return result;}
int native_count(gpointer object) __asm__("_ZNK22Fl_Native_File_Chooser5countEv");
int native_count(gpointer object){State *s=find(object);return s&&s->ready?(int)s->files->len:int_value(object,"_ZNK22Fl_Native_File_Chooser5countEv",0);}
const char *native_filename(gpointer object) __asm__("_ZNK22Fl_Native_File_Chooser8filenameEv");
const char *native_filename(gpointer object){State *s=find(object);return s&&s->ready?(s->files->len?g_ptr_array_index(s->files,0):""):text_value(object,"_ZNK22Fl_Native_File_Chooser8filenameEv");}
const char *native_filename_at(gpointer object,int index) __asm__("_ZNK22Fl_Native_File_Chooser8filenameEi");
const char *native_filename_at(gpointer object,int index){State *s=find(object);if(s&&s->ready)return index>=0&&(guint)index<s->files->len?g_ptr_array_index(s->files,index):"";const char *(*original)(gpointer,int)=symbol("_ZNK22Fl_Native_File_Chooser8filenameEi");return original?original(object,index):"";}
const char *native_error(gpointer object) __asm__("_ZNK22Fl_Native_File_Chooser6errmsgEv");
const char *native_error(gpointer object){State *s=find(object);return s&&s->ready&&s->status==2?"Native file chooser unavailable":text_value(object,"_ZNK22Fl_Native_File_Chooser6errmsgEv");}
void direct_show(gpointer object) __asm__("_ZN15Fl_File_Chooser4showEv");
void direct_show(gpointer object){State *s=get(object,FALSE);if(start(s))return;void (*original)(gpointer)=symbol("_ZN15Fl_File_Chooser4showEv");if(original)original(object);}
void direct_hide(gpointer object) __asm__("_ZN15Fl_File_Chooser4hideEv");
void direct_hide(gpointer object){State *s=find(object);if(s&&s->pending){cancel(s);s->ready=TRUE;s->status=1;g_ptr_array_set_size(s->files,0);}void (*original)(gpointer)=symbol("_ZN15Fl_File_Chooser4hideEv");if(original)original(object);}
int direct_shown(gpointer object) __asm__("_ZN15Fl_File_Chooser5shownEv");
int direct_shown(gpointer object){State *s=find(object);return s&&(s->pending||s->ready)?s->pending:int_value(object,"_ZN15Fl_File_Chooser5shownEv",0);}
int direct_visible(gpointer object) __asm__("_ZN15Fl_File_Chooser7visibleEv");
int direct_visible(gpointer object){State *s=find(object);return s&&(s->pending||s->ready)?s->pending:int_value(object,"_ZN15Fl_File_Chooser7visibleEv",0);}
int direct_count(gpointer object) __asm__("_ZN15Fl_File_Chooser5countEv");
int direct_count(gpointer object){State *s=find(object);return s&&s->ready?(int)s->files->len:int_value(object,"_ZN15Fl_File_Chooser5countEv",0);}
const char *direct_value(gpointer object,int index) __asm__("_ZN15Fl_File_Chooser5valueEi");
const char *direct_value(gpointer object,int index){State *s=find(object);if(s&&s->ready)return index>0&&(guint)index<=s->files->len?g_ptr_array_index(s->files,index-1):NULL;const char *(*original)(gpointer,int)=symbol("_ZN15Fl_File_Chooser5valueEi");return original?original(object,index):NULL;}
void direct_set_value(gpointer object,const char *value) __asm__("_ZN15Fl_File_Chooser5valueEPKc");
void direct_set_value(gpointer object,const char *value){State *s=get(object,FALSE);g_free(s->initial);s->initial=g_strdup(value);s->ready=FALSE;void (*original)(gpointer,const char *)=symbol("_ZN15Fl_File_Chooser5valueEPKc");if(original)original(object,value);}
void direct_filter(gpointer object,const char *value) __asm__("_ZN15Fl_File_Chooser6filterEPKc");
void direct_filter(gpointer object,const char *value){State *s=get(object,FALSE);g_free(s->filters);s->filters=g_strdup(value);void (*original)(gpointer,const char *)=symbol("_ZN15Fl_File_Chooser6filterEPKc");if(original)original(object,value);}
void direct_callback(gpointer object,void (*callback)(gpointer,gpointer),gpointer data) __asm__("_ZN15Fl_File_Chooser8callbackEPFvPS_PvES1_");
void direct_callback(gpointer object,void (*callback)(gpointer,gpointer),gpointer data){State *s=get(object,FALSE);s->callback=callback;s->callback_data=data;void (*original)(gpointer,void (*)(gpointer,gpointer),gpointer)=symbol("_ZN15Fl_File_Chooser8callbackEPFvPS_PvES1_");if(original)original(object,callback,data);}
int fl_wait(void) __asm__("_ZN2Fl4waitEv");
int fl_wait(void){if(pending_count){wait_for_events(.01);gpointer (*first)(void)=symbol("_ZN2Fl12first_windowEv");return pending_count||(first&&first())?1:0;}int (*original)(void)=symbol("_ZN2Fl4waitEv");return original?original():0;}
double fl_wait_timeout(double timeout) __asm__("_ZN2Fl4waitEd");
double fl_wait_timeout(double timeout){return wait_for_events(pending_count?MIN(timeout,.01):timeout);}
int fl_run(void) __asm__("_ZN2Fl3runEv");
int fl_run(void){if(!pending_count){int (*original)(void)=symbol("_ZN2Fl3runEv");return original?original():0;}gpointer (*first)(void)=symbol("_ZN2Fl12first_windowEv");while(pending_count||(first&&first()))wait_for_events(.01);return 0;}
#define DESTROY(function,mangled) void function(gpointer object) __asm__(mangled);void function(gpointer object){destroyed(object);void (*original)(gpointer)=symbol(mangled);if(original)original(object);}
DESTROY(native_d1,"_ZN22Fl_Native_File_ChooserD1Ev")
DESTROY(native_d2,"_ZN22Fl_Native_File_ChooserD2Ev")
DESTROY(direct_d1,"_ZN15Fl_File_ChooserD1Ev")
DESTROY(direct_d2,"_ZN15Fl_File_ChooserD2Ev")

int native_filter_value(gpointer object) __asm__("_ZNK22Fl_Native_File_Chooser12filter_valueEv");
int native_filter_value(gpointer object){State *s=find(object);return s&&s->ready?s->filter_index:int_value(object,"_ZNK22Fl_Native_File_Chooser12filter_valueEv",0);}
int direct_filter_value(gpointer object) __asm__("_ZN15Fl_File_Chooser12filter_valueEv");
int direct_filter_value(gpointer object){State *s=find(object);return s&&s->ready?s->filter_index:int_value(object,"_ZN15Fl_File_Chooser12filter_valueEv",0);}
#define SET_FILTER(function,mangled) void function(gpointer object,int value) __asm__(mangled);void function(gpointer object,int value){State *s=find(object);if(s)s->ready=FALSE;void (*original)(gpointer,int)=symbol(mangled);if(original)original(object,value);}
SET_FILTER(native_set_filter_value,"_ZN22Fl_Native_File_Chooser12filter_valueEi")
SET_FILTER(direct_set_filter_value,"_ZN15Fl_File_Chooser12filter_valueEi")
