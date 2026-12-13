/* SPDX-License-Identifier: MPL-2.0 */
/* Exercise the actual session, IRQ publication and event paths. Ordinary
 * archive lookup omits the two runtime objects included below. */
#include "../../ThirdParty/ARM64EMU/Bridge/runtime.c"
#define AE_PARALLEL_TEST_BOUNDARY_DEFINED 1
#include "../../ThirdParty/ARM64EMU/Bridge/parallel_runtime.c"
#include <assert.h>

#ifdef NDEBUG
#error "IRQ publication qualification requires assertions"
#endif

static bool pipe_ready(AESession *s) {
    struct pollfd fd={.fd=s->wake_pipe[0],.events=POLLIN};
    int n=poll(&fd,1,0);assert(n>=0);return n!=0;
}
static void consume(AESession *s,AEHart *h) {
    ae_wake_drain(s);atomic_store(&h->poll_pending,0);
}

/* Force the second RPC to be published while the coordinator is inside
 * tick(), with its mutex dropped and its readiness pipe disarmed. */
static bool first_replied, in_tick, queued_in_tick;
static StepResult request_pair(CPU *cpu,u64 slice,u64 limit) {
    AEParallel *p=parallel(cpu->m);
    assert(timer_publish(cpu));
    pthread_mutex_lock(&p->mutex);
    first_replied=true;
    changed(p);
    while(!in_tick)pthread_cond_wait(&p->changed,&p->mutex);
    pthread_mutex_unlock(&p->mutex);
    assert(timer_publish(cpu));
    return pd_step(cpu,slice,limit);
}
static void publish_during_tick(Machine *m) {
    AEParallel *p=parallel(m);
    pthread_mutex_lock(&p->mutex);
    if(first_replied&&!in_tick){
        assert(!p->poll_needs_wake);
        in_tick=true;
        pthread_cond_broadcast(&p->changed);
        while(pending(p)<0)pthread_cond_wait(&p->changed,&p->mutex);
        queued_in_tick=true;
    }
    pthread_mutex_unlock(&p->mutex);
}
void ae_parallel_test_boundary(CPU *cpu,unsigned point) {
    (void)cpu;
    if(point!=4||!queued_in_tick)return;
    AEParallel *p=live->parallel;
    pthread_mutex_lock(&p->mutex);
    /* Check the actual sleep decision, independent of wall time or any
     * unrelated byte still buffered in the readiness pipe. */
    assert(pending(p)<0);
    pthread_mutex_unlock(&p->mutex);
}
int main(int argc,char **argv) {
    assert(argc==2);
    char firmware[PATH_MAX];
    assert(snprintf(firmware,sizeof(firmware),"%s/irq-fw.bin",argv[1])<(int)sizeof(firmware));
    int fd=open(firmware,O_CREAT|O_EXCL|O_WRONLY,0600);assert(fd>=0);
    u32 branch=0x14000000;assert(write(fd,&branch,4)==4&&!close(fd));
    floe_ae_config cfg={.abi_version=1,.struct_size=sizeof(cfg),.ram_mib=16,
        .requested_vcpus=4,.firmware_path=firmware,.input_capacity=256,.output_capacity=4096};
    floe_ae_handle handle=0;assert(!floe_ae_create(&cfg,&handle)&&live);
    AESession *s=live;Machine *m=&s->machine;AEParallel *p=s->parallel;
    assert(p&&s->wake_pipe_ready);m->parallel_owner=p;m->parallel_ops=&operations;
    AEHart *h=&p->hart[0];consume(s,h);

    /* An already-low line has no new state to publish. It must not make the
     * coordinator's readiness pipe readable or demand another full poll. */
    u64 progress=p->progress;
    for(unsigned i=0;i<10000;i++)publish_irq(m,0,false);
    assert(p->progress==progress&&!atomic_load(&h->poll_pending)&&!pipe_ready(s));

    publish_irq(m,0,true);
    assert(atomic_load(&h->irq)&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    assert(p->progress==progress+1);consume(s,h);
    /* Repeated asserted levels still wake a sleeping worker. */
    h->halted=true;publish_irq(m,0,true);
    assert(!h->halted&&atomic_load(&h->irq)&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    assert(p->progress==progress+2);consume(s,h);

    publish_irq(m,0,false);
    assert(!atomic_load(&h->irq)&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    assert(p->progress==progress+3);
    /* Coalescing must retain an unconsumed falling edge. */
    publish_irq(m,0,false);
    assert(p->progress==progress+3&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    consume(s,h);

    atomic_store(&h->power,CPU_POWER_ON);h->sleep=CPU_SLEEP_WFE;h->halted=true;
    wake_harts(m,1);
    assert(!h->halted&&atomic_load(&h->event)&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    publish_irq(m,0,false);
    assert(atomic_load(&h->event)&&atomic_load(&h->poll_pending)&&pipe_ready(s));
    consume(s,h);
    /* A low IRQ cannot clear a pending TLB/control publication either. */
    atomic_store(&h->poll_pending,1);publish_irq(m,0,false);
    assert(atomic_load(&h->poll_pending));
    consume(s,h);

    for(unsigned i=0;i<4;i++){
        AEHart *other=&p->hart[i];atomic_store(&other->irq,false);
        atomic_store(&other->poll_pending,0);
    }
    progress=p->progress;gic_update(m->gic);
    assert(p->progress==progress&&!pipe_ready(s));
    for(unsigned i=0;i<4;i++)assert(!atomic_load(&p->hart[i].poll_pending));

    /* Completing a ticket while the coordinator is processing work needs
     * the progress publication, but does not have to write to the pipe.
     * When armed, four completions need a single unread byte. */
    pthread_mutex_lock(&p->mutex);
    progress=p->progress;
    notify_hart_progress(p);
    assert(p->progress==progress+1&&!pipe_ready(s));
    p->poll_needs_wake=true;
    for(unsigned i=0;i<4;i++)notify_hart_progress(p);
    assert(p->progress==progress+5&&pipe_ready(s));
    unsigned char bytes[8];
    assert(read(s->wake_pipe[0],bytes,sizeof(bytes))==1&&!pipe_ready(s));
    p->poll_needs_wake=true;
    notify_hart_progress(p);
    assert(read(s->wake_pipe[0],bytes,sizeof(bytes))==1&&!pipe_ready(s));

    for(unsigned i=0;i<4;i++)p->hart[i].request.state=MAIL_PENDING;
    for(unsigned round=0;round<8;round++){
        int hart=pending(p);
        assert(hart==(int)(round%4));
        p->next_mailbox=(unsigned)hart+1;
    }
    p->hart[0].request.state=MAIL_DONE;
    p->hart[1].request.state=MAIL_SERVICING;
    p->hart[2].request.state=MAIL_EMPTY;
    assert(pending(p)==3);
    p->hart[3].request.state=MAIL_EMPTY;
    assert(pending(p)==-1);
    p->hart[0].request.state=p->hart[1].request.state=MAIL_EMPTY;
    pthread_mutex_unlock(&p->mutex);
    m->parallel_ops=NULL;m->parallel_owner=NULL;

    const AEParallelCallbacks callbacks={.step=request_pair,.tick=publish_during_tick,
        .fw_service=fwcfg_service,.blk_service=virtio_blk_service,.fp_sync=fpsr_sync};
    alarm(10);
    AEParallelResult run=ae_parallel_run(s,1000000000,32,&callbacks);
    alarm(0);
    assert(queued_in_tick&&run.error==0&&run.reason==FLOE_AE_BUDGET&&run.instructions==32);
    assert(!floe_ae_destroy(handle)&&!unlink(firmware));
    puts("ARM64_IRQ_PUBLICATION_OK duplicate_low=10000 rising=1 repeated_high=1 falling=1 pending_preserved=1 event_preserved=1 gic_four_harts=1 worker_wakes_coalesced=1 fair_mailbox_order=1");
    return 0;
}
