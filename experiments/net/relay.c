/* relay: delays packets between private networks, for kernels without netem.
 *
 *   relay serve SOCKET NODE...     one TAP device "eth0" in each network /run/netns/mNODE. Prints "ready" when all exist
 *   relay ctl SOCKET link I J MICROSECONDS LOSS RATE
 *                                  packets from I to J arrive that much later. LOSS is the percentage to drop, and
 *                                  RATE the bytes per second (0 = no limit)
 *   relay ctl SOCKET down I        I loses its network, with everything on its way to and from it
 *   relay ctl SOCKET up I
 *   relay ctl SOCKET stats         how many packets, and how late they were
 *
 * It behaves like net-lib.sh with netem: IPv4 waits, ARP doesn't. After a change, packets already on their way
 * arrive as they would have. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/if_tun.h>
#include <net/if.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define N 10          /* node numbers are 1 to 9 */
#define LIMIT 20000   /* packets waiting on one link, as in net-lib.sh */
#define FRAME 1600

typedef struct packet { struct packet *next; int64_t due; int len; unsigned char data[]; } packet;
static struct { packet *head, *tail; int waiting, set; int64_t delay, rate, line_free; double loss; } link_[N][N];
static int fd[N], down[N];
static long sent, late1, late5, full, errors, unset;
static int64_t worst;

static int64_t now(void) {
   struct timespec t;
   clock_gettime(CLOCK_MONOTONIC, &t);
   return t.tv_sec * 1000000000LL + t.tv_nsec;
}
static void die(const char *what) { perror(what); exit(1); }

static void purge(int i, int j) {
   packet *p;
   while ((p = link_[i][j].head)) { link_[i][j].head = p->next; free(p); }
   link_[i][j].tail = NULL; link_[i][j].waiting = 0; link_[i][j].line_free = 0;
}

static void deliver(void) {
   int64_t t = now();
   for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) {
      packet *p;
      while ((p = link_[i][j].head) && p->due <= t) {
         int64_t late = now() - p->due;
         if (late > worst) worst = late;
         late1 += late > 1000000; late5 += late > 5000000; sent++;
         if (write(fd[j], p->data, p->len) != p->len) errors++;
         if (!(link_[i][j].head = p->next)) link_[i][j].tail = NULL;
         link_[i][j].waiting--;
         free(p);
      }
   }
}

/* a packet from node i: the last byte of the target address is the node it goes to */
static void take(int i, unsigned char *b, int len) {
   int type = len >= 14 ? b[12] << 8 | b[13] : 0, j;
   if (type == 0x0806 && len >= 42) {
      j = b[41];
      if (j < N && j != i && fd[j] >= 0 && !down[i] && !down[j] && write(fd[j], b, len) != len) errors++;
      return;
   }
   if (type != 0x0800 || len < 34) return;
   j = b[33];
   if (j >= N || j == i || fd[j] < 0 || down[i] || down[j]) return;
   if (!link_[i][j].set) { unset++; return; }
   if (link_[i][j].loss > 0 && drand48() * 100 < link_[i][j].loss) return;
   if (link_[i][j].waiting >= LIMIT) { full++; return; }
   packet *p = malloc(sizeof *p + len);
   if (!p) die("malloc");
   int64_t leaves = now();
   if (link_[i][j].rate) {   /* the line carries one packet at a time */
      if (link_[i][j].line_free > leaves) leaves = link_[i][j].line_free;
      leaves += len * 1000000000LL / link_[i][j].rate;
      link_[i][j].line_free = leaves;
   }
   p->next = NULL; p->due = leaves + link_[i][j].delay; p->len = len;
   if (link_[i][j].tail && p->due < link_[i][j].tail->due) p->due = link_[i][j].tail->due;   /* keep the order */
   memcpy(p->data, b, len);
   if (link_[i][j].tail) link_[i][j].tail->next = p; else link_[i][j].head = p;
   link_[i][j].tail = p; link_[i][j].waiting++;
}

static int node(int i) { return i >= 0 && i < N && fd[i] >= 0; }

static void control(int s) {
   char m[128], r[300] = "ok";
   struct sockaddr_un from; socklen_t size = sizeof from;
   int i, j, n = recvfrom(s, m, sizeof m - 1, 0, (void *)&from, &size);
   long delay, rate; double loss;
   if (n < 0) return;
   m[n] = 0;
   if (sscanf(m, "link %d %d %ld %lf %ld", &i, &j, &delay, &loss, &rate) == 5 && node(i) && node(j) && delay >= 0 && rate >= 0) {
      link_[i][j].delay = delay * 1000; link_[i][j].loss = loss; link_[i][j].set = 1;
      if (link_[i][j].rate != rate) link_[i][j].line_free = 0;
      link_[i][j].rate = rate;
   } else if (sscanf(m, "down %d", &i) == 1 && node(i)) {
      down[i] = 1;
      for (j = 0; j < N; j++) { purge(i, j); purge(j, i); }
   } else if (sscanf(m, "up %d", &i) == 1 && node(i)) down[i] = 0;
   else if (!strcmp(m, "stats"))
      snprintf(r, sizeof r, "%ld packets, %ld more than 1 millisecond late, %ld more than 5, worst %.2f milliseconds. "
               "Dropped: %ld full queue, %ld write errors, %ld without a delay", sent, late1, late5, worst / 1e6, full, errors, unset);
   else strcpy(r, "error");
   sendto(s, r, strlen(r), 0, (void *)&from, size);
}

static int ask(int s, const char *path, int c, char **words) {
   struct sockaddr_un me = { .sun_family = AF_UNIX }, to = { .sun_family = AF_UNIX };
   struct timeval limit = { 5, 0 };
   char m[128] = "", r[300];
   snprintf(me.sun_path, sizeof me.sun_path, "%s.%d", path, getpid());
   strncpy(to.sun_path, path, sizeof to.sun_path - 1);
   for (int k = 0; k < c; k++) {
      if (strlen(m) + strlen(words[k]) + 2 > sizeof m) return 2;
      strcat(m, words[k]);
      if (k < c - 1) strcat(m, " ");
   }
   if (bind(s, (void *)&me, sizeof me)) die("bind");
   setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
   int n = -1;
   if (sendto(s, m, strlen(m), 0, (void *)&to, sizeof to) >= 0) n = recv(s, r, sizeof r - 1, 0);
   unlink(me.sun_path);
   if (n < 0) die("relay");
   r[n] = 0;
   if (strcmp(r, "ok")) puts(r);
   return !strcmp(r, "error");
}

int main(int c, char **v) {
   if (c < 4) return 2;
   int s = socket(AF_UNIX, SOCK_DGRAM, 0);
   if (!strcmp(v[1], "ctl")) return ask(s, v[2], c - 3, v + 3);
   if (strcmp(v[1], "serve")) return 2;
   struct sockaddr_un me = { .sun_family = AF_UNIX };
   strncpy(me.sun_path, v[2], sizeof me.sun_path - 1);
   if (bind(s, (void *)&me, sizeof me)) die("bind");
   int e = epoll_create1(0);
   struct epoll_event ev = { EPOLLIN, { .fd = -1 } };
   epoll_ctl(e, EPOLL_CTL_ADD, s, &ev);
   for (int i = 0; i < N; i++) fd[i] = -1;
   for (int k = 3; k < c; k++) {
      int i = atoi(v[k]); char path[64];
      if (i < 1 || i >= N) return 2;
      snprintf(path, sizeof path, "/run/netns/m%d", i);
      int ns = open(path, O_RDONLY);
      if (ns < 0 || setns(ns, CLONE_NEWNET)) die(path);
      close(ns);
      struct ifreq r = { .ifr_flags = IFF_TAP | IFF_NO_PI };
      strcpy(r.ifr_name, "eth0");
      if ((fd[i] = open("/dev/net/tun", O_RDWR | O_NONBLOCK)) < 0 || ioctl(fd[i], TUNSETIFF, &r)) die("/dev/net/tun");
      ev.data.fd = i;
      epoll_ctl(e, EPOLL_CTL_ADD, fd[i], &ev);
   }
   struct sched_param first = { 10 };
   int realtime = !sched_setscheduler(0, SCHED_FIFO, &first);
   if (!realtime && nice(-10) < 0) { /* not allowed: the link check decides if it is good enough */ }
   printf("ready%s\n", realtime ? ", real-time" : ""); fflush(stdout);
   for (;;) {
      int64_t next = -1;
      for (int i = 0; i < N; i++) for (int j = 0; j < N; j++)
         if (link_[i][j].head && (next < 0 || link_[i][j].head->due < next)) next = link_[i][j].head->due;
      struct timespec w, *wait = NULL;
      if (next >= 0) {
         int64_t t = next - now();
         if (t < 0) t = 0;
         w.tv_sec = t / 1000000000; w.tv_nsec = t % 1000000000; wait = &w;
      }
      struct epoll_event got[N + 1];
      int n = epoll_pwait2(e, got, N + 1, wait, NULL);
      if (n < 0 && errno != EINTR) die("epoll");
      deliver();
      for (int k = 0; k < n; k++) {
         int i = got[k].data.fd, len;
         unsigned char b[FRAME];
         if (i < 0) { control(s); continue; }
         for (int q = 0; q < 64 && (len = read(fd[i], b, sizeof b)) > 0; q++) take(i, b, len);
      }
      deliver();
   }
}
