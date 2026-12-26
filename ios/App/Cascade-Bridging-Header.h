#include <stdint.h>
typedef struct MobileStream MobileStream;
char *cascade_mobile_request(const char *request);
void cascade_mobile_free(char *response);
// Each non-null response transfers ownership to Swift. A final null releases the context.
typedef void (*MobileCallback)(uintptr_t context, char *response);
MobileStream *cascade_stream_open(const char *request, uintptr_t context, MobileCallback callback);
void cascade_stream_send(const MobileStream *stream, const char *word);
void cascade_stream_close(MobileStream *stream);
