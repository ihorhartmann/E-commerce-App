package com.hartmann.e2e.support.api.response.util

const val MAX_PAGE_SIZE = 100

fun <T> itemsFromAllPages(fetchPage: (page: Int) -> Pair<List<T>, Long>): List<T> {
    val items = mutableListOf<T>()
    var page = 0
    do {
        val (pageItems, totalPages) = fetchPage(page)
        items += pageItems
        page++
    } while (page < totalPages)
    return items
}
