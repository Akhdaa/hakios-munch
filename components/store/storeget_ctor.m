#import <Foundation/Foundation.h>
extern void hakios_get_install(void);

__attribute__((constructor))
static void hakios_storeget_auto_init(void) {
    hakios_get_install();
}
