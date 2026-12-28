// Bonjour adapter shared with the native client's _cascade._tcp service.
// The TXT data contains only the listener's public identity and address.
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <dns_sd.h>
#import <arpa/inet.h>

static const char *serviceType = "_cascade._tcp";
typedef void (^Changed)(const uint8_t *, size_t);

static NSString *field(nw_txt_record_t txt, const char *key) {
    __block NSString *value = nil;
    nw_txt_record_access_key(txt, key, ^bool(const char *k, nw_txt_record_find_key_t found,
                                             const uint8_t *bytes, size_t count) {
        (void)k; (void)found;
        if (bytes && count && count <= 255) {
            value = [[NSString alloc] initWithBytes:bytes length:count encoding:NSUTF8StringEncoding];
        }
        return true;
    });
    return value;
}

static NSDictionary *record(nw_browse_result_t result) {
    if (!result) return nil;
    nw_txt_record_t txt = nw_browse_result_copy_txt_record_object(result);
    if (!txt) return nil;
    NSString *identity = field(txt, "id"), *host = field(txt, "host"), *port = field(txt, "port");
    if (!identity || !host || !port) return nil;
    return @{@"id":identity, @"host":host, @"port":port, @"name":field(txt, "name") ?: host};
}

void *cascade_nearby_start(Changed changed) {
    nw_browse_descriptor_t descriptor = nw_browse_descriptor_create_bonjour_service(serviceType, NULL);
    if (!descriptor) return NULL;
    nw_browse_descriptor_set_include_txt_record(descriptor, true);
    nw_parameters_t parameters = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL,
                                                                  NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_browser_t browser = nw_browser_create(descriptor, parameters);
    if (!browser) return NULL;
    nw_browser_set_queue(browser, dispatch_get_main_queue());
    NSMutableDictionary *results = [NSMutableDictionary dictionary];
    nw_browser_set_browse_results_changed_handler(browser, ^(nw_browse_result_t before,
                                                              nw_browse_result_t after, bool last) {
        NSDictionary *old = record(before), *next = record(after);
        if (old) [results removeObjectForKey:old[@"id"]];
        if (next && results.count < 128) results[next[@"id"]] = next;
        if (last) {
            NSData *data = [NSJSONSerialization dataWithJSONObject:results.allValues options:0 error:NULL];
            if (data) changed(data.bytes, data.length);
        }
    });
    nw_browser_set_state_changed_handler(browser, ^(nw_browser_state_t state, nw_error_t error) {
        if (state == nw_browser_state_failed || (state == nw_browser_state_waiting && error)) {
            [results removeAllObjects];
            changed(NULL, 0);
        } else if (state == nw_browser_state_ready && !results.count) {
            changed((const uint8_t *)"[]", 2);
        }
    });
    nw_browser_start(browser);
    return (__bridge_retained void *)browser;
}
void cascade_nearby_stop(void *context) {
    nw_browser_t browser = (__bridge_transfer nw_browser_t)context;
    nw_browser_cancel(browser);
}

static void registered(DNSServiceRef service, DNSServiceFlags flags, DNSServiceErrorType error,
                       const char *name, const char *type, const char *domain, void *context) {
    (void)service; (void)flags; (void)name; (void)type; (void)domain; (void)context;
    if (error) NSLog(@"Cascade Bonjour registration failed (%d)", error);
}

void *cascade_broadcast_start(const char *identity, uint16_t port) {
    if (!identity || !port) return NULL;
    NSString *host = CFBridgingRelease(SCDynamicStoreCopyLocalHostName(NULL));
    NSString *name = CFBridgingRelease(SCDynamicStoreCopyComputerName(NULL, NULL));
    if (!host.length) return NULL;
    if (!name.length) name = host;
    NSDictionary *values = @{@"id":@(identity), @"name":name,
                             @"host":[host stringByAppendingString:@".local"], @"port":@(port).stringValue};
    TXTRecordRef txt;
    TXTRecordCreate(&txt, 0, NULL);
    DNSServiceErrorType error = kDNSServiceErr_NoError;
    for (NSString *key in values) {
        NSData *data = [values[key] dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length + key.length + 1 > 255) {error = kDNSServiceErr_BadParam; break;}
        error = TXTRecordSetValue(&txt, key.UTF8String, (uint8_t)data.length, data.bytes);
        if (error) break;
    }
    DNSServiceRef service = NULL;
    if (!error) {
        error = DNSServiceRegister(&service, 0, 0, name.UTF8String, serviceType, NULL, NULL,
                                  htons(port), TXTRecordGetLength(&txt), TXTRecordGetBytesPtr(&txt),
                                  registered, NULL);
    }
    TXTRecordDeallocate(&txt);
    if (error || !service) return NULL;
    if (DNSServiceSetDispatchQueue(service, dispatch_get_main_queue())) {
        DNSServiceRefDeallocate(service);
        return NULL;
    }
    return service;
}

void cascade_broadcast_stop(void *service) {
    DNSServiceRefDeallocate(service);
}
