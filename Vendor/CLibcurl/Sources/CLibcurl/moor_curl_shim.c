#include "CLibcurl.h"

CURLcode moor_curl_setopt_long(CURL *handle, CURLoption option, long value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_setopt_str(CURL *handle, CURLoption option, const char *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_setopt_slist(CURL *handle, CURLoption option, struct curl_slist *list) {
    return curl_easy_setopt(handle, option, list);
}

CURLcode moor_curl_setopt_write_func(CURL *handle,
                                     size_t (*callback)(char *, size_t, size_t, void *),
                                     void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_WRITEDATA, userdata);
}

CURLcode moor_curl_setopt_read_func(CURL *handle,
                                    size_t (*callback)(char *, size_t, size_t, void *),
                                    void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_READFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_READDATA, userdata);
}
