<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" session="true" %>
<%
    Integer count = (Integer) session.getAttribute("count");
    count = (count == null) ? 1 : count + 1;
    session.setAttribute("count", count);
    String host = java.net.InetAddress.getLocalHost().getHostName();
%>
<!DOCTYPE html>
<html lang="ko">
<head><meta charset="UTF-8"><title>@@SERVICE@@ - OS-Setup HA sample</title>
<style>
 body{font-family:Arial,"Malgun Gothic",sans-serif;margin:32px;color:#1f2a37}
 table{border-collapse:collapse}td,th{border:1px solid #c9d1db;padding:6px 12px;text-align:left}
 th{background:#eef3fa}
</style></head>
<body>
<h2>@@SERVICE@@ 응답 노드 정보</h2>
<table>
 <tr><th>서비스(컨텍스트)</th><td>/@@SERVICE@@</td></tr>
 <tr><th>컨테이너</th><td>@@INSTANCE@@ (HTTP <%= request.getLocalPort() %>)</td></tr>
 <tr><th>노드</th><td>VM@@NODE_ID@@ / <%= host %> / @@NODE_IP@@</td></tr>
 <tr><th>세션 ID</th><td><%= session.getId() %></td></tr>
 <tr><th>세션 카운터</th><td><b><%= count %></b> (새로고침할 때마다 1씩 증가 - 다른 VM 이 응답해도 이어지면 세션 복제 정상)</td></tr>
</table>
<p><a href="/">전체 HA 확인 화면으로</a></p>
</body></html>
