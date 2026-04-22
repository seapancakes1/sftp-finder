#ifndef CLIBCURL_H
#define CLIBCURL_H

// Re-expose libcurl's public API to Swift.
#include <curl/curl.h>

// Typed wrappers around curl_easy_setopt. libcurl's setopt is a C variadic
// function, which Swift's C importer cannot call directly. Each shim handles
// one argument shape we use.

CURLcode moor_curl_setopt_long(CURL *handle, CURLoption option, long value);

CURLcode moor_curl_setopt_str(CURL *handle, CURLoption option, const char *value);

CURLcode moor_curl_setopt_slist(CURL *handle, CURLoption option, struct curl_slist *list);

CURLcode moor_curl_setopt_write_func(CURL *handle,
                                     size_t (*callback)(char *, size_t, size_t, void *),
                                     void *userdata);

CURLcode moor_curl_setopt_read_func(CURL *handle,
                                    size_t (*callback)(char *, size_t, size_t, void *),
                                    void *userdata);

#endif
