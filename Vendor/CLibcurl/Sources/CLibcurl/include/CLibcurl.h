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

// Added for FTPFileSystem (MoorCore/Remote/FTP).

/// Header callback (also receives FTP control-connection replies).
CURLcode moor_curl_setopt_header_func(CURL *handle,
                                      size_t (*callback)(char *, size_t, size_t, void *),
                                      void *userdata);

/// Transfer progress callback; returning non-zero aborts the transfer with
/// CURLE_ABORTED_BY_CALLBACK.
CURLcode moor_curl_setopt_xferinfo_func(CURL *handle,
                                        int (*callback)(void *, curl_off_t, curl_off_t, curl_off_t, curl_off_t),
                                        void *userdata);

CURLcode moor_curl_setopt_offt(CURL *handle, CURLoption option, curl_off_t value);

/// For options that take a writable buffer, e.g. CURLOPT_ERRORBUFFER.
CURLcode moor_curl_setopt_ptr(CURL *handle, CURLoption option, void *value);

CURLcode moor_curl_getinfo_long(CURL *handle, CURLINFO info, long *out);
CURLcode moor_curl_getinfo_double(CURL *handle, CURLINFO info, double *out);

#endif
