<?php
header("Content-type: application/json");

function endsWith( $haystack, $needle ) {
    $length = strlen( $needle );
    if( !$length ) {
        return true;
    }
    return substr( $haystack, -$length ) === $needle;
}

function startsWith( $haystack, $needle ) {
    $length = strlen( $needle );
    return substr( $haystack, 0, $length ) === $needle;
}

$cacheObjectJson = json_encode(apcu_cache_info());

$cacheObject = json_decode($cacheObjectJson);

$memoryUsageMapbender = 0;

mb_obj($mapbenderCaches)->variables = array();

foreach ($cacheObject->cache_list as $cacheEntry) {
    if ( startsWith($cacheEntry->info, "mapbender:") ) {
        foreach ($cacheEntry as $key => $value){
            if ( endsWith( $key, "time" ) ) {
                $cacheEntry->{$key} = date('d-m-Y H:i:s', $value);
            }
        }
        $mapbenderCaches->variables[] = $cacheEntry;
        $memoryUsageMapbender = $memoryUsageMapbender + $cacheEntry->mem_size;
    }
}
mb_obj($mapbenderCaches)->mem_usage = $memoryUsageMapbender / 1000000;

$apcInfoJson = json_encode($mapbenderCaches);


print($apcInfoJson);
?>
