#include <gtk/gtk.h>
#include <string.h>
static int result=0;static gboolean nested=FALSE;
static void response(GtkDialog *dialog,gint code,gpointer data){
 if(data){result=code==GTK_RESPONSE_ACCEPT?0:15;gtk_main_quit();return;}
 if(nested)return;
 nested=TRUE;
 if(gtk_dialog_run(dialog)!=GTK_RESPONSE_CANCEL)result=12;
 gtk_widget_destroy(GTK_WIDGET(dialog));g_object_unref(dialog);
}
static gboolean reuse(gpointer dialog){gtk_widget_hide(dialog);gtk_widget_show(dialog);return G_SOURCE_REMOVE;}
int main(int argc,char **argv){
 gtk_init(&argc,&argv);
 GtkWidget *dialog=gtk_file_chooser_dialog_new("Porthole probe: cancel",NULL,GTK_FILE_CHOOSER_ACTION_OPEN,"Cancel",GTK_RESPONSE_CANCEL,"Open",GTK_RESPONSE_ACCEPT,NULL);
 gtk_window_set_title(GTK_WINDOW(dialog),"Porthole probe: open");g_object_ref_sink(dialog);
 gboolean immediate=argc>1&&strcmp(argv[1],"reuse")==0;
 g_signal_connect(dialog,"response",G_CALLBACK(response),immediate?dialog:NULL);
 if(immediate){gtk_widget_show(dialog);g_timeout_add(10,reuse,dialog);gtk_main();gtk_widget_destroy(dialog);g_object_unref(dialog);}
 else{if(gtk_dialog_run(GTK_DIALOG(dialog))!=GTK_RESPONSE_ACCEPT)return 13;}
 if(result)return result;g_print("PASS GTK chooser recursive-run/destruction or immediate reuse\n");return 0;
}
