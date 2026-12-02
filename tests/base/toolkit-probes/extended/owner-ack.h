#ifndef PORTHOLE_PROBE_OWNER_ACK_H
#define PORTHOLE_PROBE_OWNER_ACK_H
#include <QObject>
#include <QApplication>
#include <QTimerEvent>
#include <poll.h>
#include <unistd.h>
#include <functional>
// Keep the process alive until the synthetic Mac peer sees cancellation. This
// proves owner-close cleanup, independent of VM scheduling or process-exit cleanup.
class OwnerAck:public QObject {
 std::function<void()> startedCallback;bool started;
protected:
 void timerEvent(QTimerEvent *) {
  struct pollfd fd={0,POLLIN,0};char byte=0;
  if(::poll(&fd,1,0)>0&&(fd.revents&POLLIN)&&::read(0,&byte,1)==1){
   if(byte=='S'&&!started){started=true;if(startedCallback)startedCallback();}
   else if(byte=='C'){received=true;qApp->quit();}
  }
 }
public:
 bool received;
 explicit OwnerAck(std::function<void()> callback):startedCallback(callback),started(false),received(false){startTimer(10);}
};
#endif
