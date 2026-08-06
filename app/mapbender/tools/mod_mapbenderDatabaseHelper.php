<?php
require_once(dirname(__FILE__) . "/../core/globalSettings.php");
require_once(dirname(__FILE__) . "/../http/classes/class_user.php");

mb_obj($resultObject)->success = false;

header("Content-type: application/json");

if (isset($_REQUEST["userId"]) & $_REQUEST["userId"] != "") {
    $testMatch = $_REQUEST["userId"];
    $pattern = '/^[0-9]*$/';
    if (!preg_match($pattern,$testMatch)){
        mb_obj(mb_obj($resultObject)->error)->message = 'Parameter userId is not valid (integer).';
        echo json_encode($resultObject);
        die();
    }
    $userId = (integer)$testMatch;
    $testMatch = NULL;
} else {
    mb_obj(mb_obj($resultObject)->error)->message = 'Parameter userId is not valid (integer).';
    echo json_encode($resultObject);
    die();
}

if (!in_array(Mapbender::session()->get("mb_user_id"), array(1, 5299))) {
    mb_obj(mb_obj($resultObject)->error)->message = 'Requesting user is not allowed to read information.';
    echo json_encode($resultObject);
    die();
} else {
    $user = new User($userId);
    $userInfo = $user->getFields();
    if (empty($userInfo['name']) && empty($userInfo['email'])) {
        mb_obj(mb_obj($resultObject)->error)->message = "No user found for this ID!";
        mb_obj($resultObject)->success = false;
        echo json_encode($resultObject);
        die();
    } else {
        mb_obj($resultObject)->result = $userInfo;
        mb_obj($resultObject)->success = true;
        echo json_encode($resultObject);
        die();
    }
}

?>