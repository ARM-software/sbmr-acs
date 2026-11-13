# Copyright (c) 2023-2026, Arm Limited or its affiliates. All rights reserved.
# SPDX-License-Identifier : Apache-2.0
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

*** Settings ***

Documentation      Module to test Redfish Virtual Media Action Uri
Resource           ../lib/bmc_redfish_resource.robot
Resource           ../lib/utils.robot
Library            ../lib/sol_pty.py    WITH NAME    SolPty

Suite Setup        Redfish.Login
Suite Teardown     Suite Teardown Execution


*** Test Cases ***

Test Redfish Virtual Media Action Uri
    [Documentation]  Verify Redfish Virtual Media Action Uri
    [Tags]  M21_USB_1_Redfish_Virtual_Media_Action_Uri

    # create payload to patch network protocol URI with VirtualMedia
    # ProtocolEnabled to be True. Ignore the response
    ${vm_status}=  Create Dictionary  ProtocolEnabled=${True}
    ${payload}=  Create Dictionary  VirtualMedia=${vm_status}

    Redfish.Patch  ${REDFISH_NW_PROTOCOL_URI}  body=&{payload}
    ...  valid_status_codes=[]

    # wait for new values to take effect
    Sleep  ${NETWORK_TIMEOUT}s

    ${members}=  Redfish.Get Members List
    ...  /redfish/v1/Managers/${BMC_ID}/VirtualMedia

    # Assume only one virtual media
    ${resp}=  Redfish.Get Properties  ${members}[0]

    ${eject_uri}=  Set Variable  ${resp['Actions']['#VirtualMedia.EjectMedia']['target']}
    ${insert_uri}=  Set Variable  ${resp['Actions']['#VirtualMedia.InsertMedia']['target']}

    # Make sure no image was inserted
    IF    $resp.get('Inserted', False)
        Redfish.Post    ${eject_uri}
    END

    # Ensure the host is powered on.
    Power On VM Host If Needed

    Sleep  5 sec

    ${block_device_state}=    Capture Block Device State

    # Create payload and insert image
    ${payload}=  Create Dictionary
    ...    Image=${VM_URL}

    # add custom parameters to payload, if provided by user
    Run Keyword If  '${VM_USER}' != '${EMPTY}'
    ...  Set to Dictionary  ${payload}  UserName  ${VM_USER}

    Run Keyword If  '${VM_PASSWD}' != '${EMPTY}'
    ...  Set to Dictionary  ${payload}  Password  ${VM_PASSWD}

    Run Keyword If  '${VM_TRANSFER_PROTO_TYPE}' != '${EMPTY}'
    ...  Set to Dictionary  ${payload}  TransferProtocolType  ${VM_TRANSFER_PROTO_TYPE}

    Run Keyword If  '${VM_TRANSFER_METHOD}' != '${EMPTY}'
    ...  Set to Dictionary  ${payload}  TransferMethod  ${VM_TRANSFER_METHOD}

    Run Keyword If  '${VM_WRITE_PROT}' != '${EMPTY}'
    ...  Set to Dictionary  ${payload}  WriteProtected  ${VM_WRITE_PROT}

    # Allow asynchronous insertion, without retrying this non-idempotent POST.
    ${insert_status}    ${insert_message}=    Run Keyword And Ignore Error
    ...    Redfish.Post
    ...    ${insert_uri}
    ...    body=&{payload}
    ...    timeout=180
    ...    max_retry=0

    IF    $insert_status != 'PASS'
        Log    InsertMedia returned an error; verifying resource state: ${insert_message}    WARN
    END

    Sleep  5 sec

    # Check image was inserted correctly
    ${resp}=  Redfish.Get Properties  ${members}[0]
    Should Be Equal  ${resp['Image']}  ${VM_URL}
    Should Be Equal  ${resp['Inserted']}  ${True}

    # check if custom parameters inserted correctly
    Run Keyword If  '${VM_TRANSFER_PROTO_TYPE}' != '${EMPTY}'
    ...  Should Be Equal  ${resp['TransferProtocolType']}  ${VM_TRANSFER_PROTO_TYPE}

    Run Keyword If  '${VM_TRANSFER_METHOD}' != '${EMPTY}'
    ...  Should Be Equal  ${resp['TransferMethod']}  ${VM_TRANSFER_METHOD}

    Run Keyword If  '${VM_WRITE_PROT}' != '${EMPTY}'
    ...  Should Be Equal  ${resp['WriteProtected']}  ${VM_WRITE_PROT}

    # Verify Virtual Media from host using SOL and eject
    Verify VM From Host    ${eject_uri}    ${block_device_state}


*** Keywords ***

Power On VM Host If Needed
    ${system_uri}=    Set Variable    /redfish/v1/Systems/${SYSTEM_ID}
    ${power_state}=    Redfish.Get Attribute    ${system_uri}    PowerState

    IF    '${power_state}' == 'Off'
        ${target}=    redfish_utils.Get Target Actions
        ...    ${system_uri}    ComputerSystem.Reset
        IF    $target is None
            ${target}=    Set Variable
            ...    ${system_uri}/Actions/ComputerSystem.Reset
        END

        ${payload}=    Create Dictionary    ResetType=On
        Redfish.Post    ${target}    body=&{payload}
    END


Capture Block Device State
    SolPty.Connect To SOL Host
    ...    ${SOL_TYPE}    ${SOL_LOGIN_OUTPUT}
    ...    ${SOL_LOGIN_USERNAME}    ${SOL_LOGIN_PASSWORD}
    ...    ${SOL_LOGIN_TIMEOUT}

    TRY
        ${state}    ${rc}=    SolPty.Execute SOL Command
        ...    lsblk -nrpo NAME,TYPE,PKNAME,TRAN    ${SOL_TYPE}
        Should Be Equal As Integers    ${rc}    0
    FINALLY
        SolPty.Close SOL Connection    ${SOL_TYPE}    ${SOL_LOGIN_OUTPUT}
    END

    RETURN    ${state}


Detect And Verify VM
    [Arguments]    ${block_device_state}

    ${output}    ${rc}=    SolPty.Execute SOL Command
    ...    sudo -n mkdir -p /mnt/sbmr_vm    ${SOL_TYPE}
    Should Be Equal As Integers    ${rc}    0

    ${current_state}    ${lsblk_rc}=    SolPty.Execute SOL Command
    ...    timeout 5s lsblk -nrpo NAME,TYPE,PKNAME,TRAN    ${SOL_TYPE}
    Should Be Equal As Integers    ${lsblk_rc}    0
    ...    Failed to capture block-device state after Virtual Media insertion

    ${current_lines}=    Split To Lines    ${current_state}
    ${baseline_lines}=    Split To Lines    ${block_device_state}
    ${devices}=    Create List
    FOR    ${line}    IN    @{current_lines}
        IF    $line.strip() and $line not in $baseline_lines
            ${fields}=    Split String    ${line}
            Append To List    ${devices}    ${fields}[0]
        END
    END

    ${usb_devices}=    Create List
    FOR    ${device}    IN    @{devices}
        ${output}    ${usb_rc}=    SolPty.Execute SOL Command
        ...    lsblk -sno TRAN ${device} | grep -qw usb    ${SOL_TYPE}
        IF    ${usb_rc} == 0
            Append To List    ${usb_devices}    ${device}
        END
    END

    FOR    ${device}    IN    @{usb_devices}
        ${output}    ${rc}=    SolPty.Execute SOL Command
        ...    sudo -n mount -o ro,nosuid,nodev,noexec ${device} /mnt/sbmr_vm
        ...    ${SOL_TYPE}

        IF    ${rc} == 0
            ${output}    ${umount_rc}=    SolPty.Execute SOL Command
            ...    sudo -n umount /mnt/sbmr_vm    ${SOL_TYPE}
            Should Be Equal As Integers    ${umount_rc}    0
            RETURN    ${device}
        END
    END

    Fail    Virtual Media not detected or contents not accessible


Verify VM From Host
    [Arguments]    ${eject_uri}    ${block_device_state}

    ${connected}=    Set Variable    ${False}
    ${vm_device}=    Set Variable    ${EMPTY}

    TRY
        SolPty.Connect To SOL Host
        ...    ${SOL_TYPE}    ${SOL_LOGIN_OUTPUT}
        ...    ${SOL_LOGIN_USERNAME}    ${SOL_LOGIN_PASSWORD}
        ...    ${SOL_LOGIN_TIMEOUT}
        ${connected}=    Set Variable    ${True}

        ${vm_device}=    Wait Until Keyword Succeeds
        ...    30s    2s    Detect And Verify VM    ${block_device_state}

    FINALLY
        # Always attempt ejection.
        ${login_status}    ${login_message}=    Run Keyword And Ignore Error
        ...    Redfish.Login
        IF    $login_status == 'PASS'
            ${status}    ${message}=    Run Keyword And Ignore Error
            ...    Redfish.Post    ${eject_uri}
        ELSE
            ${status}=    Set Variable    FAIL
            ${message}=    Set Variable
            ...    Redfish login before EjectMedia failed: ${login_message}
        END

        TRY
            IF    $connected and $status == 'PASS' and $vm_device != ''
                Wait Until Keyword Succeeds
                ...    30s    2s    VM Must Be Ejected
                ...    ${vm_device}    ${block_device_state}
            END
        FINALLY
            IF    $connected
                SolPty.Close SOL Connection
                ...    ${SOL_TYPE}    ${SOL_LOGIN_OUTPUT}
            END
        END

        IF    $status != 'PASS'
            Log    Redfish EjectMedia cleanup failed: ${message}    WARN
            IF    $vm_device != ''
                Fail    Redfish EjectMedia failed: ${message}
            END
        END
    END

VM Must Be Ejected
    [Arguments]    ${device}    ${block_device_state}

    ${current_state}    ${lsblk_rc}=    SolPty.Execute SOL Command
    ...    timeout 5s lsblk -nrpo NAME,TYPE,PKNAME,TRAN    ${SOL_TYPE}
    Should Be Equal As Integers    ${lsblk_rc}    0
    ...    Failed to capture block-device state after Virtual Media ejection

    ${original_entry}=    Get Block Device Entry
    ...    ${block_device_state}    ${device}
    ${current_entry}=    Get Block Device Entry
    ...    ${current_state}    ${device}

    IF    $current_entry == $original_entry
        RETURN
    END

    ${output}    ${rc}=    SolPty.Execute SOL Command
    ...    sudo -n dd if=${device} of=/dev/null bs=2048 count=1 status=none
    ...    ${SOL_TYPE}

    Should Not Be Equal As Integers    ${rc}    0
    ...    Virtual Media is still readable on ${device}


Get Block Device Entry
    [Arguments]    ${state}    ${device}

    ${lines}=    Split To Lines    ${state}
    FOR    ${line}    IN    @{lines}
        ${fields}=    Split String    ${line}
        IF    $fields and $fields[0] == $device
            RETURN    ${line}
        END
    END

    RETURN    ${EMPTY}

Suite Teardown Execution
    [Documentation]  Do the post suite teardown

    Run Keyword And Ignore Error
    ...    SolPty.Close SOL Connection    ${SOL_TYPE}    ${SOL_LOGIN_OUTPUT}
    Redfish Delete All Sessions
